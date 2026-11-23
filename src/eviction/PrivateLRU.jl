# Exclusive callers own queue links. Shared entries carry no list pointers.
# State packs the incarnation, one membership per queue, and two status bits
# (0 = live, 1 = editing, 2 = free).
const LRU_MEMBER = UInt64(4)

mutable struct SharedLRUEntry{S,K}
    const explicit::Bool
    const id::UInt32
    @atomic state::UInt64
    @atomic key::K
    @atomic value::Union{Empty,S}
end

# Julia stores atomic unions as references. Wide inline keys would use a runtime lock.
@inline shared_entry_type(::Type{S}, ::Type{K}) where {S,K} =
    SharedLRUEntry{S,sizeof(K) > 2sizeof(Int) ? Union{Nothing,K} : K}

mutable struct PrivateLRUQueue{E,L,P}
    const step::UInt64
    const capacity::Int
    count::Int
    const entries::Vector{E}
    # Two adjacent words per node; linear access keeps the fixed stride in code.
    const links::MemoryRef{UInt32}
    const positions::MemoryRef{P}
    oldest::UInt32
    newest::UInt32
    vacant::UInt32
    # Stable registry for finding free entries, never a shared mutable allocator.
    const pool::Vector{E}
    const free::Vector{E}
    free_count::Int
    @atomic last_leaf::L
    # Separate adjacent queues' mutable fields.
    const padding::NTuple{8,UInt64}
end

function PrivateLRUQueue{E,L,P}(key, number, quota, capacity, queues, last_leaf::L) where {E,L,P}
    step = LRU_MEMBER * nextpow(UInt64(2), UInt64(queues) + 1)
    pool = [E(false,UInt32((number-1)*quota+i),2,key,EMPTY) for i in 1:quota]
    links = Memory{UInt32}(undef,2quota)
    fill!(links,0)
    for i in 1:quota
        links[2i] = UInt32(i == quota ? 0 : i+1)
    end
    return PrivateLRUQueue{E,L,P}(step,quota,0,Vector{E}(undef,quota),
        memoryref(links),memoryref(fill!(Memory{P}(undef,capacity),0)),
        0,0,1,pool,copy(pool),quota,last_leaf,ntuple(_->UInt64(0),8))
end

@inline managed_stored_type(::Type, queue::PrivateLRUQueue) = eltype(queue.entries)
@inline private_state(entry) = @atomic :acquire entry.state
@inline private_live(state) = state != 0 && state & 3 == 0
@inline private_incarnation(q,state) = state & ~(q.step-1)
@inline private_members(q,state) = (state & (q.step-LRU_MEMBER)) >> 2
@inline private_matches(q,state,version) = state & (~(q.step-1) | UInt64(3)) == version

@inline function private_unlink!(q,index)
    @inbounds memoryref(q.positions,q.entries[index].id)[] = 0
    return queue_unlink!(q,index)
end

@inline remove_mapping!(map, entry, defer::Val) = remove_mapping!(map, entry)

# The caller's membership keeps this incarnation live until its decrement.
@inline function private_reclaim!(cache,q,entry,state,defer::Val=Val(false))
    while true
        last = private_members(q,state) == 1
        next = last ? private_incarnation(q,state) | 1 : state - LRU_MEMBER
        claimed = @atomicreplace :acquire_release :acquire entry.state state => next
        if claimed.success
            last || return false
            remove_mapping!(cache.map,entry,defer)
            return true
        end
        state = claimed.old
    end
end

@inline function private_free!(q,entry,version)
    @atomic :release entry.value = EMPTY
    @atomic :release entry.state = version | 2
    # A bounded local hint list; the immutable pool registry also finds free
    # entries if another queue has already collected more than its own quota.
    if q.free_count < q.capacity
        q.free_count += 1
        @inbounds q.free[q.free_count] = entry
    end
    return nothing
end

@inline function prefetch_shared_state(entry::E) where E
    GC.@preserve entry begin
        address = Ptr{UInt8}(pointer_from_objref(entry)) + fieldoffset(E, Base.fieldindex(E, :state))
        ccall("llvm.prefetch.p0", llvmcall, Cvoid, (Ptr{UInt8}, Int32, Int32, Int32), address, 1, 3, 1)
    end
    return nothing
end

# A successful CAS pins the key and value. Retry changes in ownership count
# only while this is still the same live incarnation.
@inline function private_join!(cache,q,entry,key)
    # Only this caller changes q.vacant, so its lookup can overlap the request for write access.
    prefetch_shared_state(entry)
    vacant = q.vacant
    state = private_state(entry)
    private_live(state) || return false
    (@atomic :acquire entry.key) == key || return false
    version = private_incarnation(q,state)
    while true
        claim = @atomicreplace :acquire_release :acquire entry.state state => (state + LRU_MEMBER)
        if claim.success
            private_record!(cache,q,entry,vacant)
            return true
        end
        state = claim.old
        private_matches(q,state,version) || return false
    end
end

# Record a claimed membership, or the first membership of an entry under publication.
@inline function private_record!(cache,q,entry,vacant=q.vacant)
    if vacant == 0
        private_add!(cache,q,entry)
    else
        private_append!(q,entry,vacant)
    end
    return nothing
end

@inline function private_append!(q,entry,index)
    queue_append!(q,index)
    @inbounds memoryref(q.positions,entry.id)[] = index
    @inbounds q.entries[index] = entry
    return nothing
end

@noinline function private_add!(cache,q,entry)
    index = q.oldest
    old = @inbounds q.entries[index]
    state = private_state(old)
    if private_reclaim!(cache,q,old,state,Val(true))
        private_free!(q,old,private_incarnation(q,state))
    end
    # Replace the oldest membership in place; count and vacant stay valid.
    @inbounds memoryref(q.positions,old.id)[] = 0
    queue_touch!(q,index)
    @inbounds memoryref(q.positions,entry.id)[] = index
    @inbounds q.entries[index] = entry
    return nothing
end

@inline function private_claim_free!(q,entry)
    # Incarnations start at step; zero can report a failed ownership claim.
    state = private_state(entry)
    state & 3 == 2 || return UInt64(0)
    version = Base.checked_add(private_incarnation(q,state),q.step)
    claimed = @atomicreplace :acquire_release :acquire entry.state state => (version | 1)
    return claimed.success ? version : UInt64(0)
end

@inline function private_reserve!(cache,q)
    while q.free_count > 0
        entry = @inbounds q.free[q.free_count]
        q.free_count -= 1
        version = private_claim_free!(q,entry)
        version != 0 && return (entry,UInt32(0),version)
    end
    while q.count > 0
        index = q.oldest
        entry = @inbounds q.entries[index]
        state = private_state(entry)
        nextversion = Base.checked_add(private_incarnation(q,state),q.step)
        reclaimed = private_reclaim!(cache,q,entry,state)
        if reclaimed
            @atomic :release entry.state = nextversion | 1
            return (entry,index,nextversion)
        end
        private_unlink!(q,index)
    end
    entry,version = private_find_free!(cache,q)
    return (entry,UInt32(0),version)
end

@noinline function private_find_free!(cache,q)
    # Cold path: local victims still belonged to other queues. Claim a free entry
    # from a fixed registry; no shared count, allocator lock, or new entry object.
    while true
        for queue in cache.eviction.queues, entry in queue.pool
            version = private_claim_free!(q,entry)
            version != 0 && return (entry,version)
        end
        yield() # another caller may currently hold the remaining free entries
    end
end

# Diagnostic only, after callers have stopped. Queue counts include duplicates.
function resident_count(management::MultiQueue)
    return sum(private_live(private_state(entry)) for q in management.queues for entry in q.pool)
end
