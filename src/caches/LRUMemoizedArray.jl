# Bounded cache construction and access. Queue code owns order and entry reuse.
"""
    LRUMemoizedArray(generator, map; capacity, concurrent=false, queues=nothing, likely_repeat=false)

Retain up to `capacity` generated values in LRU order. Capacity must be positive and fit in `UInt32`.
Set `likely_repeat=true` for consecutive scalar reads of the same coordinate. This checks the queue’s newest entry first.

Concurrent callers use queue handles. The queue count defaults to `Threads.nthreads(:default)` and must divide capacity.
Each queue tracks its own LRU order. A generated value stays cached until its last queue drops it.

Assignment pins a value outside the capacity limit. A concurrent handle can assign to empty or pinned coordinates.
Assigning to a generated or in-flight coordinate through a handle throws `ArgumentError`.
"""
struct LRUMemoizedArray{V,N,M,G,D,Q,Concurrent,LikelyRepeat} <: AbstractMemoizedArray{V,N,M}
    map::M
    generator::G
    domain::D
    eviction::Q
end

Base.@constprop :aggressive function LRUMemoizedArray(generator, config::MapConfig; capacity::Int,
    concurrent::Bool=false, queues::Union{Nothing,Int}=nothing, likely_repeat::Bool=false)
    return LRUMemoizedArray(generator, config, Val(concurrent); capacity, queues, likely_repeat)
end

function LRUMemoizedArray(generator, config::MapConfig{V}, ::Val{Concurrent}; capacity::Int,
    queues::Union{Nothing,Int}=nothing, likely_repeat::Bool=false) where {V,Concurrent}
    if capacity < 1
        throw(ArgumentError("capacity must be positive"))
    end
    if capacity > typemax(UInt32)
        throw(ArgumentError("LRU capacity must fit UInt32 entry IDs"))
    end
    if Concurrent
        count = queues === nothing ? Threads.nthreads(:default) : queues
        if count < 1 || capacity < count || capacity % count != 0
            throw(ArgumentError("capacity must be divisible by the positive queue count and at least as large; supply queues explicitly if the default is unsuitable"))
        end
        if !(config isa Union{ArrayMapConfig,ExpandingArrayMapConfig,DictMapConfig,RadixMapConfig,SubtreeRadixMapConfig})
            throw(ArgumentError("unsupported concurrent LRUMemoizedArray config"))
        end
        map, domain = if config isa Union{RadixMapConfig,SubtreeRadixMapConfig}
            make_cache_map(SharedLRUEntry, V, config; concurrent=true, capacity, queues=count)
        elseif config isa DictMapConfig
            make_cache_map(SharedLRUEntry, V, config; concurrent=true, capacity)
        else
            make_cache_map(SharedLRUEntry, V, config; concurrent=true)
        end
        quota = capacity ÷ count
        key = queue_key(map)
        E = shared_entry_type(concurrent_value_type(V),typeof(key))
        last_leaf = if map isa ConcurrentTreeMap && config.cache_last_leaf
            map isa ConcurrentSubtreeRadixMap ? map.central_leaf : map.empty_node
        else
            nothing
        end
        # Positions index the local queue. Entry IDs still span the entire cache.
        position_type = quota <= typemax(UInt16) ? UInt16 : UInt32
        Q = PrivateLRUQueue{E,typeof(last_leaf),position_type}
        eviction = MultiQueue(Q[Q(key, i, quota, capacity, count, last_leaf) for i in 1:count])
    else
        if queues !== nothing && queues != 1
            throw(ArgumentError("serial LRUMemoizedArray uses exactly one queue"))
        end
        map, domain = make_cache_map(SerialLRUEntry, V, config)
        eviction = SerialLRUQueue(typeof(map.empty), capacity)
    end
    return LRUMemoizedArray{V,length(domain),typeof(map),typeof(generator),typeof(domain),typeof(eviction),Concurrent,likely_repeat}(
        map, generator, domain, eviction)
end

resident_count(cache::LRUMemoizedArray) = resident_count(cache.eviction)
resident_count(queue::SerialLRUQueue) = queue.count

@inline function cache_get(cache::LRUMemoizedArray{V,N,M}, lookup, indices::Tuple) where {V,N,M<:Union{ArrayMap,ExpandingArrayMap,TreeMap}}
    key, routing, slot, hint = lookup
    if slot !== nothing
        stored = prepared_entry(slot, hint)
        if stored !== cache.map.empty
            stored.explicit && return stored.value
            queue_touch!(cache.eviction, stored.id)
            return stored.value
        end
    end
    generated = cache.generator(indices...)
    value = generated isa V ? generated : (convert(V, generated)::V)
    # Nested requests may grow the map; reserve before eviction can change it.
    slot = reserve!(cache.map, key, routing, slot, hint)
    stored = slot_entry(slot)
    if stored !== cache.map.empty
        # A nested generator or conversion may have completed this key already.
        stored.explicit && return stored.value
        stored.value = value
        queue_touch!(cache.eviction, stored.id)
        return value
    end
    # Keep a tree destination alive when eviction empties that leaf.
    map_retain!(cache.map, slot)
    stored = serial_insert!(cache, cache.eviction, key, value)
    slot_publish!(slot, stored)
    return value
end

@inline function cache_get(cache::LRUMemoizedArray{V,N,M}, lookup, indices::Tuple) where {V,N,M<:LRUDictMap}
    key, hashed, stored, hint = lookup
    if stored !== nothing
        stored.explicit && return stored.value
        queue_touch!(cache.eviction, stored.id)
        return stored.value
    end
    generated = cache.generator(indices...)
    value = generated isa V ? generated : (convert(V, generated)::V)
    return dict_lru_insert!(cache, key, hashed, hint..., value)
end

struct QueueHandle{V,N,M<:Union{ConcurrentArrayMap,ConcurrentExpandingArrayMap,ConcurrentDictMap,ConcurrentTreeMap},C,Q} <: AbstractMemoizedArray{V,N,M}
    cache::C
    queue::Q
end

Base.@propagate_inbounds last_entry(cache::LRUMemoizedArray{V,N,M,G,D,Q,false}, indices) where {V,N,M,G,D,Q} =
    last_entry(cache, cache.eviction, indices)
Base.@propagate_inbounds last_entry(handle::QueueHandle, indices) = last_entry(handle.cache, handle.queue, indices)

Base.@propagate_inbounds function last_entry(cache::LRUMemoizedArray{V,N,M,G,D,Q,Concurrent,LikelyRepeat}, queue, indices) where {V,N,M,G,D,Q,Concurrent,LikelyRepeat}
    LikelyRepeat || return nothing
    index = queue.newest
    index == 0 && return nothing
    stored = @inbounds queue.entries[index]
    # Queue membership keeps this key and value live throughout the read.
    key = if Concurrent
        @atomic :acquire stored.key
    elseif cache.map isa LRUDictMap
        stored.key.coordinates
    else
        stored.key
    end
    return key == cache_key(cache, indices) ? stored : nothing
end

@inline ready_value(::QueueHandle{V}, stored::SharedLRUEntry) where V =
    decode_value(V, (@atomic :acquire stored.value))::V

"""
    queue_handle(cache::LRUMemoizedArray, i)

Select concurrent queue `i`. Each queue must have only one active caller;
different queues can be used concurrently. Selection does not acquire a lock.
"""
function queue_handle(cache::LRUMemoizedArray{V,N,M,G,D,Q,true}, i::Integer) where {V,N,M,G,D,Q}
    checkbounds(cache.eviction.queues, i)
    queue = @inbounds cache.eviction.queues[i]
    return QueueHandle{V,N,M,typeof(cache),typeof(queue)}(cache, queue)
end

"""
    queue_handles(cache::LRUMemoizedArray)

Return all concurrent queue handles as a tuple.
"""
function queue_handles(cache::LRUMemoizedArray{V,N,M,G,D,Q,true}) where {V,N,M,G,D,Q}
    return ntuple(i -> queue_handle(cache, i), length(cache.eviction.queues))
end

"""
    with_queue(f, cache::LRUMemoizedArray)

Call `f(handle)` with an available concurrent queue; release it on return or exception.
Do not use explicit handles concurrently with automatic selection on the same cache.
"""
function with_queue(f::F, cache::LRUMemoizedArray{V,N,M,G,D,Q,true}) where {F,V,N,M,G,D,Q}
    claims = cache.eviction.claims
    while true
        for i in eachindex(claims)
            if trylock(@inbounds claims[i])
                try
                    return f(queue_handle(cache, i))
                finally
                    unlock(@inbounds claims[i])
                end
            end
        end
        yield()
    end
end
Base.size(handle::QueueHandle) = size(handle.cache)
Base.axes(handle::QueueHandle) = axes(handle.cache)
Base.@propagate_inbounds cache_key(handle::QueueHandle, indices::Tuple) = cache_key(handle.cache, indices)
Base.@propagate_inbounds map_lookup(handle::QueueHandle, indices::Tuple) = map_lookup(handle.cache, indices)
@inline entry(handle::QueueHandle, key) = entry(handle.cache, key)
@inline ready_entry(handle::QueueHandle, stored) = ready_entry(handle.cache, stored)
@inline ready_entry(cache::LRUMemoizedArray{V,N,M,G,D,Q,true}, stored) where {V,N,M,G,D,Q} =
    stored isa SharedLRUEntry
cache_get(::LRUMemoizedArray{V,N,M,G,D,Q,true}, key, indices::Tuple) where {V,N,M,G,D,Q} =
    throw(ArgumentError("use queue_handle(cache, i) or with_queue(f, cache) to request values"))
@inline function cache_get(handle::QueueHandle, lookup, indices::Tuple)
    key, _, ref, _ = lookup
    return private_get(handle.cache, handle.queue, ref, key, indices)
end

@inline function cache_get(handle::QueueHandle{V,N,M}, lookup, indices::Tuple) where {V,N,M<:ConcurrentDictMap}
    key, hashed, record, _ = lookup
    if record === nothing
        return dict_handle_miss!(handle, key, hashed, indices)
    end
    return private_get(handle.cache, handle.queue, record, key, indices, slot_entry(record), record)
end

@noinline function dict_handle_miss!(handle, key, hashed, indices)
    record = map_reserve!(handle.cache.map, key, hashed)
    return private_get(handle.cache, handle.queue, record, key, indices, slot_entry(record), record)
end

Base.axes(handle::QueueHandle{V,N,M}) where {V,N,M<:Union{ConcurrentDictMap,ConcurrentTreeMap}} = axes(handle.cache)
Base.size(handle::QueueHandle{V,N,M}) where {V,N,M<:Union{ConcurrentDictMap,ConcurrentTreeMap}} = size(handle.cache)
Base.size(handle::QueueHandle{V,N,M}, d::Int) where {V,N,M<:Union{ConcurrentDictMap,ConcurrentTreeMap}} = size(handle.cache,d)
Base.length(handle::QueueHandle{V,N,M}) where {V,N,M<:Union{ConcurrentDictMap,ConcurrentTreeMap}} = length(handle.cache)
Base.@propagate_inbounds cache_key(handle::QueueHandle{V,N,M}, key::NTuple{N,Int}) where {V,N,M<:Union{ConcurrentDictMap,ConcurrentTreeMap}} =
    cache_key(handle.cache,key)
Base.@propagate_inbounds map_lookup(handle::QueueHandle{V,N,M}, key::NTuple{N,Int}) where {V,N,M<:Union{ConcurrentDictMap,ConcurrentTreeMap}} =
    map_lookup(handle.cache,key)

# Detached leaves contain only empty slots. A populated slot thus proves that
# the remembered leaf was live at the instant of the load.
@inline function queue_tree_probe(handle, encoded)
    map = handle.cache.map
    leaf = @atomic :acquire handle.queue.last_leaf
    if leaf !== nothing && leaf !== map.empty_node && tree_matches(map, encoded, leaf.prefix, 0)
        slot = tree_result(leaf, tree_address(map, encoded, 0), Val(true))
        stored = slot_entry(slot)
        if stored !== EMPTY || permanent_leaf(map, leaf) || (@atomic :acquire leaf.retention.count) >= 0
            return slot, stored
        end
    end
    slot = tree_find(map, encoded, root_index(map, encoded), Val(true))
    slot === nothing && return nothing, EMPTY
    if leaf !== nothing
        @atomic :release handle.queue.last_leaf = slot.leaf
    end
    return slot, slot_entry(slot)
end

Base.@propagate_inbounds function cache_get(handle::QueueHandle{V,N,M}, indices::NTuple{N,Int}) where {V,N,M<:ConcurrentTreeMap}
    @boundscheck checkbounds(handle.cache, indices...)
    encoded = encode_coordinates(indices, cache_offset(handle.cache))
    slot, stored = queue_tree_probe(handle, encoded)
    slot === nothing && return tree_handle_miss!(handle, indices, encoded)
    # Recover the slot's element type after the lookup so misses avoid boxing.
    ref = slot.reference
    return private_get(handle.cache, handle.queue, ref, indices, indices, stored::eltype(ref.mem), slot.leaf)
end

@inline function entry(handle::QueueHandle{V,N,M}, key) where {V,N,M<:ConcurrentTreeMap}
    return last(queue_tree_probe(handle, encode_coordinates(key, cache_offset(handle.cache))))
end

@inline function cache_get(handle::QueueHandle{V,N,M}, lookup, indices::Tuple) where {V,N,M<:ConcurrentTreeMap}
    key, routing, ref, leaf = lookup
    if ref === nothing
        return tree_handle_miss!(handle, key, routing)
    end
    return private_get(handle.cache, handle.queue, ref, key, indices, slot_entry(ref), leaf)
end

@noinline function tree_handle_miss!(handle, key, routing)
    slot = map_reserve!(handle.cache.map, key, routing, Val(true))
    if (@atomic :acquire handle.queue.last_leaf) !== nothing
        @atomic :release handle.queue.last_leaf = slot.leaf
    end
    return private_get(handle.cache, handle.queue, slot, key, key)
end

Base.size(handle::QueueHandle{V,N,M}) where {V,N,M<:ConcurrentExpandingArrayMap} = size(handle.cache)
Base.axes(handle::QueueHandle{V,N,M}) where {V,N,M<:ConcurrentExpandingArrayMap} = axes(handle.cache)
@inline entry(handle::QueueHandle{V,N,M}, key) where {V,N,M<:ConcurrentExpandingArrayMap} = entry(handle.cache, key)
@inline cache_key(handle::QueueHandle{V,N,M}, indices::NTuple{N,Int}) where {V,N,M<:ConcurrentExpandingArrayMap} =
    cache_key(handle.cache, indices)
@inline map_lookup(handle::QueueHandle{V,N,M}, indices::NTuple{N,Int}) where {V,N,M<:ConcurrentExpandingArrayMap} =
    map_lookup(handle.cache, indices)

@inline function cache_get(handle::QueueHandle{V,N,M}, lookup, indices::Tuple) where {V,N,M<:ConcurrentExpandingArrayMap}
    key, allocation, reference, _ = lookup
    if reference === nothing
        return expanding_request!(handle, key, indices)
    end
    return private_get(handle.cache, handle.queue, reference, key, indices, slot_entry(reference), allocation)
end

@noinline function expanding_request!(handle, key, indices)
    allocation = grow_allocation!(handle.cache.map, key)
    reference = allocation_slot(allocation, key)
    return private_get(handle.cache, handle.queue, reference, key, indices, slot_entry(reference), allocation)
end

# Exchange pairs with waiter registration. Joined callers retain their outcome
# even when another request immediately evicts and recycles the resident entry.
@inline function managed_publish!(ref, stored, outcome)
    previous = slot_exchange!(ref, stored, GENERATING)
    if previous isa GenerateWait
        slot_publish!(previous.reference, outcome)
    end
    return nothing
end

@inline managed_publish!(store, ref, stored, outcome) = managed_publish!(ref, stored, outcome)
@inline claim_slot!(store, key, ref, expected, desired) = claim_slot!(ref, expected, desired)
@inline claimed_slot(ref, claim) = ref

@inline function private_get(cache::LRUMemoizedArray{V},q,ref,key,indices,stored=slot_entry(ref),allocation=nothing) where V
    if stored isa managed_stored_type(V,q)
        stored.explicit && return decode_value(V, (@atomic :acquire stored.value))::V
        index = @inbounds memoryref(q.positions,stored.id)[]
        if index != 0
            # The local membership pins this entry until this queue drops it.
            queue_touch!(q,index)
        elseif !private_join!(cache,q,stored,key)
            return private_miss!(cache,q,ref,key,indices,stored,allocation)::V
        end
        return decode_value(V, (@atomic :acquire stored.value))::V
    end
    return private_miss!(cache,q,ref,key,indices,stored,allocation)::V
end

@inline private_miss!(cache,q,ref,key,indices,stored,::Nothing) =
    private_miss!(cache,q,ref,key,indices,stored)

@noinline function private_miss!(cache,q,ref,key,indices,stored,allocation::ExpandingAllocation)
    slot = ExpandingSlot(cache.map,allocation,ref,key)
    return @inline private_miss!(cache,q,slot,key,indices,stored)
end

@noinline function private_miss!(cache,q,ref,key,indices,stored,record::ConcurrentHashRecord)
    slot = DictSlot(cache.map,record)
    return @inline private_miss!(cache,q,slot,key,indices,stored)
end

@noinline function private_miss!(cache,q,ref,key,indices,stored,leaf::ConcurrentTreeLeaf)
    slot = ConcurrentLeafSlot(leaf,ref)
    # Keep the slot as a call argument across generator exception handling.
    return private_miss!(cache,q,slot,key,indices,stored)
end

@inline function private_generate!(cache::LRUMemoizedArray{V},q,ref,key,indices) where V
    # Generation runs before entry ownership or queue mutation, including nested
    # generator calls. Failed generations preserve the existing residents.
    value = try
        generated = cache.generator(indices...)
        generated isa V ? generated : (convert(V,generated)::V)
    catch error
        failure = GenerationFailure(error)
        managed_publish!(cache.map,ref,failure,failure)
        rethrow()
    end
    outcome = encode_value(V,value)
    entry,index,version = private_reserve!(cache,q)
    @atomic :release entry.key = key
    @atomic :release entry.value = outcome
    if index == 0
        private_record!(cache,q,entry)
    else
        queue_touch!(q,index)
    end
    # Publish while the incarnation remains exclusively claimed. Registered
    # waiters retain the value independently of subsequent entry reuse.
    managed_publish!(cache.map,ref,entry,outcome)
    @atomic :release entry.state = version | LRU_MEMBER
    return value
end

@noinline function private_miss!(cache::LRUMemoizedArray{V},q,ref,key,indices,stored) where V
    if stored === EMPTY
        claim = claim_slot!(cache.map,key,ref,EMPTY,GENERATING)
        claim.success && return private_generate!(cache,q,claimed_slot(ref,claim),key,indices)
        stored = claim.old
    end
    return private_contended!(cache,q,ref,key,indices,stored)::V
end

@noinline function private_contended!(cache::LRUMemoizedArray{V},q,ref,key,indices,stored) where V
    S = concurrent_value_type(V)
    while true
        if stored === EMPTY
            claim = claim_slot!(cache.map,key,ref,EMPTY,GENERATING)
            claim.success && return private_generate!(cache,q,claimed_slot(ref,claim),key,indices)
            stored = claim.old
            continue
        elseif stored === GENERATING
            pending = GenerateWait{S}()
            claim = claim_slot!(cache.map,key,ref,GENERATING,pending)
            claim.success && return wait_generated(V,pending.reference)
            stored = claim.old
            continue
        elseif stored isa GenerateWait{S}
            return wait_generated(V,stored.reference)
        elseif stored isa GenerationFailure
            throw(stored.error)
        elseif stored === RELOCATED
            stored = slot_entry(ref)
            continue
        elseif stored isa managed_stored_type(V,q)
            stored.explicit && return decode_value(V, (@atomic :acquire stored.value))::V
            index = @inbounds memoryref(q.positions,stored.id)[]
            if index != 0
                # This queue held the membership when we read the requested slot.
                queue_touch!(q,index)
                return decode_value(V, (@atomic :acquire stored.value))::V
            elseif private_join!(cache,q,stored,key)
                return decode_value(V, (@atomic :acquire stored.value))::V
            end
        end
        yield()
        stored = slot_entry(ref)
    end
end


# Conversion precedes lookup: user-defined conversion may itself access the cache.
Base.@propagate_inbounds function Base.setindex!(cache::LRUMemoizedArray{V,N,M,G,D,Q,false}, value,
    indices::Vararg{Int,N}) where {V,N,M,G,D,Q}
    value = value isa V ? value : (convert(V,value)::V)
    return cache_set!(cache,value,map_lookup(cache,indices))
end

Base.@propagate_inbounds Base.setindex!(cache::LRUMemoizedArray, value, key::CartesianIndex) =
    setindex!(cache,value,Tuple(key)...)

function cache_set!(cache::LRUMemoizedArray, value, lookup)
    key,routing,slot,hint = lookup
    stored = typeof(cache.map.empty)(UInt32(0),true)
    stored.key = key
    stored.value = value
    slot = reserve!(cache.map,key,routing,slot,hint)
    previous = slot_entry(slot)
    if previous === cache.map.empty
        map_retain!(cache.map,slot)
    elseif !previous.explicit
        queue_unlink!(cache.eviction,previous.id)
    end
    slot_publish!(slot,stored)
    return value
end

function cache_set!(cache::LRUMemoizedArray{V,N,M}, value, lookup) where {V,N,M<:LRUDictMap}
    return dict_lru_set!(cache,value,lookup)
end

Base.@propagate_inbounds function Base.setindex!(handle::QueueHandle{V,N}, value,
    indices::Vararg{Int,N}) where {V,N}
    value = value isa V ? value : (convert(V,value)::V)
    key,routing,reference,hint = map_lookup(handle,indices)
    slot = assignment_slot(handle.cache.map,key,routing,reference,hint)
    return private_set!(handle.cache,handle.queue,slot,key,value)
end

Base.@propagate_inbounds Base.setindex!(handle::QueueHandle, value, key::CartesianIndex) =
    setindex!(handle,value,Tuple(key)...)

function private_set!(cache::LRUMemoizedArray{V},q,slot,key,value) where V
    entry = managed_stored_type(V,q)(true,UInt32(0),UInt64(0),key,encode_value(V,value))
    while true
        previous = slot_entry(slot)
        if previous !== EMPTY && !(previous isa managed_stored_type(V,q) && previous.explicit)
            throw(ArgumentError("concurrent LRU assignment requires an empty slot or a pinned value"))
        end
        claim = claim_slot!(cache.map,key,slot,previous,entry)
        slot = claimed_slot(slot,claim)
        claim.success && return value
        yield()
    end
end
