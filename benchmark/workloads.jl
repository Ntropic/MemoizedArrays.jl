read_workload(keys) = keys, readrepeats

# Bring existing empty slots and preallocated LRU memory onto the requesting core.
# Dict records are allocated during timed generation; setup does not reserve keys.
function touch_empty!(reader,keys)
    cache = reader isa MemoizedArrays.QueueHandle ? reader.cache : reader
    JA = MemoizedArrays
    if !(cache.map isa Union{JA.DictMap,JA.LRUDictMap,JA.ConcurrentDictMap})
        for key in keys
            ref = JA.map_slot(cache.map,JA.cache_key(cache,(key,)),nothing)
            @assert JA.slot_entry(ref) === cache.map.empty
            JA.slot_publish!(ref,cache.map.empty)
        end
    end
    if reader isa MemoizedArrays.QueueHandle
        q = reader.queue
        resetkey = zero.(JA.cache_key(cache,(1,)))
        @assert q.count == 0
        fill!(q.positions.mem,0)
        for i in 1:q.capacity
            entry=q.pool[i]
            @atomic :monotonic entry.state=UInt64(2)
            @atomic :monotonic entry.key=resetkey
            @atomic :monotonic entry.value=JA.EMPTY
            q.free[i]=entry
            q.pool[i]=entry
            q.entries[i]=entry
            q.links.mem[2i-1]=0
            q.links.mem[2i]=UInt32(i==q.capacity ? 0 : i+1)
        end
        q.count=0
        q.oldest=q.newest=UInt32(0)
        q.vacant=UInt32(1)
        q.free_count=q.capacity
    elseif reader isa LRUMemoizedArray
        q = reader.eviction
        resetkey = zero.(JA.cache_key(cache,(1,)))
        Key = fieldtype(eltype(q.entries),:key)
        if Key <: JA.DictLocation
            resetkey = Key(resetkey,hash(resetkey),0)
        end
        @assert q.count == 0
        for i in 1:q.capacity
            entry=q.entries[i]
            entry.key=resetkey
            entry.value=payload
            q.entries[i]=entry
        end
        fill!(q.links.mem,0)
        for i in 1:q.capacity
            q.links.mem[2i]=UInt32(i==q.capacity ? 0 : i+1)
        end
        q.vacant=UInt32(1)
        q.oldest=q.newest=UInt32(0)
        q.count=0
    end
    return nothing
end

function makecase(name, callers, capacity, domain; block_shape=(8, 8), likely_repeat=false)
    base = replace(name, r"-serial$" => "")
    base in ("memoized", "lru", "expanding", "expanding-lru", "dict", "dict-lru") ||
        name in treecases || throw(ArgumentError("unknown case $name"))
    config = startswith(name, "dict") ? DictMap{Matrix{Float64}}(domain) :
        startswith(name, "expanding") ? ExpandingArrayMap{Matrix{Float64}}(domain; increment=8) :
        startswith(name, "radix") ? RadixMap{Matrix{Float64}}(domain; block_shape) :
        startswith(name, "subtree") ? SubtreeRadixMap{Matrix{Float64}}(domain; block_shape) : ArrayMap{Matrix{Float64}}(domain)
    concurrent = !endswith(name, "serial")
    bounded = occursin("lru", name)
    cache = bounded ?
        LRUMemoizedArray(Returns(payload), config; capacity, concurrent, queues=callers, likely_repeat) :
        MemoizedArray(Returns(payload), config; concurrent)
    readers = bounded && concurrent ? [queue_handle(cache, w) for w in 1:callers] : fill(cache, callers)
    return cache, readers
end

function sample(name, callers, operation, inboxes, outboxes)
    if name in treecases
        return tree_sample(name, callers, operation, inboxes, outboxes)
    end
    capacity = parse(Int,get(ENV,"QUEUE_CAPACITY",operation === :generate ? "32768" : "8192"))
    count = operation === :evict ? parse(Int,get(ENV,"QUEUE_EVICT_COUNT","32768")) : capacity
    extent = operation === :evict ? capacity + count : capacity
    cache, readers = makecase(name, callers, capacity, (extent,))
    @assert count % callers == 0
    width = count ÷ callers
    rng = Xoshiro(2028)
    offset = operation === :evict ? capacity : 0
    keys = [shuffle(rng, collect(offset+(w-1)*width+1:offset+w*width)) for w in 1:callers]
    if operation === :read
        for w in 1:callers
            consume(readers[w], (w-1)*width+1:w*width, 1)
        end
    end
    repeats = operation === :read ? readrepeats : 1
    if operation === :read
        keys, repeats = read_workload(keys)
    end
    prepare = w -> if operation === :generate
        ()->touch_empty!(readers[w],keys[w])
    elseif operation === :evict
        ()->begin
            touch_empty!(readers[w],keys[w])
            consume(readers[w],(w-1)*(capacity÷callers)+1:w*(capacity÷callers),1)
        end
    else
        ()->nothing
    end
    result = run_sample(readers, keys, repeats, operation === :read, prepare, inboxes, outboxes)
    if operation in (:read,:generate)
        @assert all(key->isready(cache,key),1:count)
    end
    return result
end

# Central generation batches independent caches so 63 insertions per central leaf
# provide a measurable window. Every caller shares the caches, but owns disjoint keys.
struct TreeBenchmarkBatch{C}
    caches::Vector{C}
end
@inline Base.getindex(batch::TreeBenchmarkBatch, key::Tuple{Int,CartesianIndex{2}}) =
    @inbounds batch.caches[key[1]][key[2]]

function tree_touch_empty!(cache, keys)
    cache = cache isa MemoizedArrays.QueueHandle ? cache.cache : cache
    for key in keys
        lookup = MemoizedArrays.map_lookup(cache, Tuple(key))
        ref = cache.map isa MemoizedArrays.TreeMap ?
            MemoizedArrays.map_slot(cache.map, lookup[1], lookup[2]) : lookup[3]
        @assert MemoizedArrays.slot_entry(ref) === cache.map.empty
        MemoizedArrays.slot_publish!(ref, cache.map.empty)
    end
end

# The caller owns queue bookkeeping; warming never resets resident memberships.
function tree_touch_queue!(reader)
    if reader isa MemoizedArrays.QueueHandle
        for entry in reader.queue.pool
            state = @atomic :monotonic entry.state
            @atomic :monotonic entry.state = state
        end
    elseif reader isa LRUMemoizedArray
        for entry in reader.eviction.entries
            entry.value = payload
        end
    end
    return nothing
end

struct ReadinessProbe{R}
    reader::R
end

function consume(probe::ReadinessProbe, keys, repeats)
    ready = 0
    for _ in 1:repeats, key in keys
        ready += @inbounds isready(probe.reader, key)
    end
    return ready
end

function tree_replacement_sample(name, callers, operation, domain, inboxes, outboxes)
    pairs = 960
    @assert pairs % callers == 0
    if operation === :collapse
        # Each victim and survivor are the only children of their level-one branch.
        cache, readers = makecase(name, callers, 2pairs, (0:512(pairs+1), 0:600))
        order = shuffle(Xoshiro(2027), collect(1:pairs))
        width = pairs ÷ callers
        groups = [order[(w-1)*width+1:w*width] for w in 1:callers]
        at(i, offset) = CartesianIndex(512i + offset, 512)
        for (reader, group) in zip(readers, groups)
            consume(reader, [at(i, 0) for i in group], 1)
            consume(reader, [at(i, 8) for i in group], 1)
        end
        requests = [[at(i, 9) for i in group] for group in groups]
        result = run_sample(readers, requests, 1, false, w -> () -> nothing, inboxes, outboxes)
        @assert all(i -> MemoizedArrays.map_lookup(cache, Tuple(at(i, 0)))[4] === nothing &&
            isready(cache, at(i, 8)) && isready(cache, at(i, 9)), order)
        return result
    end
    origins = vec(collect(CartesianIndices((-31:32, -31:32))))
    leaves = shuffle!(Xoshiro(2027), filter(!=(CartesianIndex(0, 0)), origins))
    key(i) = 8 * leaves[i]
    existing = operation in (Symbol("existing-keep"), Symbol("existing-prune"))
    keep = operation in (Symbol("existing-keep"), Symbol("new-keep"))
    victims = key.(1:pairs)
    targets = key.(pairs+1:2pairs)
    # A second resident in a leaf controls whether it exists before or after eviction.
    offset = CartesianIndex(1, 0)
    victim_anchors = [key((keep ? 0 : 2pairs) + i) + offset for i in 1:pairs]
    target_anchors = [key((existing ? pairs : 3pairs) + i) + offset for i in 1:pairs]
    cache, readers = makecase(name, callers, 3pairs, domain)
    width = pairs ÷ callers
    ranges = [(w-1)*width+1:w*width for w in 1:callers]
    requests = [targets[r] for r in ranges]
    for (reader, r) in zip(readers, ranges), keys in (victims, victim_anchors, target_anchors)
        consume(reader, view(keys, r), 1)
    end
    hasleaf(k) = MemoizedArrays.map_lookup(cache, Tuple(k))[4] !== nothing
    @assert all(k -> hasleaf(k) == existing && !isready(cache, k), targets)
    result = run_sample(readers, requests, 1, false, w -> () -> nothing, inboxes, outboxes)
    @assert all(k -> hasleaf(k) == keep && !isready(cache, k), victims)
    @assert all(k -> isready(cache, k), targets) && MemoizedArrays.resident_count(cache) == 3pairs
    return result
end

# Keep the request coordinates fixed across block shapes. At widths 4, 8 and 16
# each of these keys requires a separate leaf.
function tree_isolated_sample(name, callers, inboxes, outboxes)
    keys = shuffle!(Xoshiro(2027), [32 * k for k in vec(collect(CartesianIndices((64, 64))))])
    @assert length(keys) % callers == 0
    side = parse(Int, get(ENV, "QUEUE_TREE_BLOCK", "8"))
    cache, readers = makecase(name, callers, length(keys), (0:2048, 0:2048); block_shape=(side, side))
    width = length(keys) ÷ callers
    requests = [keys[(w-1)*width+1:w*width] for w in 1:callers]
    result = run_sample(readers, requests, 1, false, w -> () -> nothing, inboxes, outboxes)
    @assert MemoizedArrays.resident_count(cache) == length(keys)
    return result
end

function tree_repeat_sample(name, callers, operation, likely_repeat, inboxes, outboxes)
    _, readers = makecase(name, callers, 4096 * callers, unbound(2); likely_repeat)
    requests = map(1:callers) do w
        x = 125 + 64 * (w - 1)
        if operation === Symbol("same-coordinate")
            return fill(CartesianIndex(x, 125), 64)
        end
        side = operation === Symbol("cycle-patch") ? 64 : 8
        patch = vec(collect(CartesianIndices((x:x+side-1, 125:124+side))))
        return operation === Symbol("four-per-coordinate") ? repeat(patch; inner=4) : patch
    end
    # Give every pattern the same timed read count after the worker warms its queue.
    passes = 262144 ÷ length(first(requests))
    result = run_sample(readers, requests, passes, true, w -> () -> nothing, inboxes, outboxes)
    @assert all(reader.queue.count == length(unique(keys)) for (reader, keys) in zip(readers, requests))
    return result
end

function tree_shared_sample(name, callers, operation, inboxes, outboxes)
    domain = (-251:260, -251:260)
    keys = vec(collect(CartesianIndices((125:188, 125:188))))
    # The seeding queue retains every key throughout the measurement.
    cache, readers = makecase(name, callers + 1, (callers + 1) * length(keys), domain)
    consume(pop!(readers), keys, 1)
    warm = operation === Symbol("read-shared")
    result = run_sample(readers, fill(keys, callers), 1, warm, w -> () -> nothing, inboxes, outboxes)
    @assert all(reader -> reader.queue.count == length(keys), readers)
    @assert MemoizedArrays.resident_count(cache) == length(keys)
    return result
end

function tree_mixed_sample(name, callers, operation, domain, inboxes, outboxes)
    capacity, requests = 8192, 160_000
    hot = vec(collect(CartesianIndices((125:132, 125:132))))
    @assert length(hot) % callers == 0 && requests % callers == 0
    cold = shuffle!(Xoshiro(402), filter(k -> !(k in hot), vec(collect(CartesianIndices(domain)))))
    side = parse(Int, get(ENV, "QUEUE_TREE_BLOCK", "8"))
    cache, readers = makecase(name, callers, capacity, domain; block_shape=(side, side))
    stride = operation === :miss0 ? requests + 1 : operation === :miss1 ? 100 : 20
    width, warm_width = requests ÷ callers, length(hot) ÷ callers
    @assert operation === :miss0 || width % stride == 0
    keys = map(1:callers) do w
        working = hot[(w-1)*warm_width+1:w*warm_width]
        prefill = (capacity - length(hot)) ÷ callers
        consume(readers[w], view(cold, (w-1)*prefill+1:w*prefill), 1)
        consume(readers[w], working, 1)
        start = capacity - length(hot) + (w-1) * (width ÷ stride)
        phase = operation === :miss0 ? 0 : fld((w-1)*stride, callers)
        [mod(j+phase, stride) == 0 ? cold[start + fld(j+phase, stride)] :
            working[mod1(j, warm_width)] for j in 1:width]
    end
    @assert all(k -> isready(cache, k), hot)
    result = run_sample(readers, keys, 1, false, w -> () -> nothing, inboxes, outboxes)
    @assert all(k -> isready(cache, k), hot) && MemoizedArrays.resident_count(cache) == capacity
    return result
end

function tree_sample(name, callers, operation, inboxes, outboxes)
    domain = (-251:260, -251:260)
    if operation in replacement_operations
        return tree_replacement_sample(name, callers, operation, domain, inboxes, outboxes)
    elseif operation === Symbol("generate-isolated")
        return tree_isolated_sample(name, callers, inboxes, outboxes)
    elseif operation in shared_operations
        return tree_shared_sample(name, callers, operation, inboxes, outboxes)
    elseif operation in mixed_operations
        return tree_mixed_sample(name, callers, operation, domain, inboxes, outboxes)
    end
    offcenter = operation in (Symbol("read-leaf"), Symbol("ready-leaf"))
    axis = offcenter ? (125:132) : (-3:4)
    leaf_keys = vec(collect(CartesianIndices((axis, axis))))
    candidates = vec(collect(CartesianIndices(domain)))
    rng = Xoshiro(2028)
    if operation in (Symbol("generate-central"), Symbol("evict-central"))
        batches = parse(Int, get(ENV, "QUEUE_TREE_BATCHES", "64"))
        evict = operation === Symbol("evict-central")
        outside = shuffle(rng, filter(key -> !(key in leaf_keys), candidates))
        residents = evict ? outside[1:480] : [leaf_keys[1]; outside[1:448]]
        requests = evict ? leaf_keys[33:64] : leaf_keys[2:64]
        @assert !evict || 32 % callers == 0
        setups = [makecase(name, callers, 512, domain) for _ in 1:batches]
        caches = first.(setups)
        readers = [TreeBenchmarkBatch([setup[2][w] for setup in setups]) for w in 1:callers]
        partitions = [requests[1+fld((w-1)*length(requests),callers):fld(w*length(requests),callers)] for w in 1:callers]
        for (_, handles) in setups
            offset = 0
            for w in 1:callers
                if evict
                    consume(handles[w], leaf_keys[1+(w-1)*(32÷callers):w*(32÷callers)], 1)
                    count = 480 ÷ callers
                else
                    # Leave precisely this queue's 7/8 (or63 serial) entry slots free.
                    count = 512 ÷ callers - length(partitions[w])
                end
                consume(handles[w], residents[offset+1:offset+count], 1)
                offset += count
            end
            @assert offset == length(residents)
        end
        keys = [[(i, key) for i in 1:batches for key in partitions[w]] for w in 1:callers]
        prepare = w -> () -> begin
            for i in 1:batches
                handle = setups[i][2][w]
                tree_touch_queue!(handle)
                tree_touch_empty!(handle, partitions[w])
            end
        end
        result = run_sample(readers, keys, 1, false, prepare, inboxes, outboxes)
        for cache in caches
            @assert all(key -> isready(cache, key), requests)
            @assert all(key -> isready(cache, key), residents)
            if evict
                @assert all(key -> !isready(cache, key), leaf_keys[1:32])
            else
                @assert all(key -> isready(cache, key), leaf_keys)
            end
            cache isa LRUMemoizedArray && @assert MemoizedArrays.resident_count(cache) == 512
        end
        return result
    end

    one_leaf = offcenter || operation === Symbol("read-central")
    isread = one_leaf || operation === Symbol("read-spread")
    evict = operation === Symbol("evict-spread")
    count = parse(Int, get(ENV, evict ? "QUEUE_EVICT_COUNT" : "QUEUE_CAPACITY", isread ? "8192" : "32768"))
    @assert count % callers == 0
    if !isread && !evict
        filter!(key -> mod(key[1]+3,8) != 0 || mod(key[2]+3,8) != 0, candidates)
    end
    shuffled = shuffle(rng, candidates)
    capacity = isread ? 0 : evict ?
        parse(Int,get(ENV,"QUEUE_CAPACITY","8192")) :
        operation === Symbol("generate-existing") ? count+4096 : count
    requested = evict ? shuffled[capacity+1:capacity+count] : shuffled[1:count]
    seeds = if isread
        unique([requested; leaf_keys])
    elseif evict
        shuffled[1:capacity]
    elseif operation === Symbol("generate-existing")
        unique(CartesianIndex(fld(key[1]+3,8)*8-3, fld(key[2]+3,8)*8-3) for key in requested)
    else
        @assert operation === Symbol("generate-structural")
        CartesianIndex{2}[]
    end
    isread && (capacity = 8cld(length(seeds),8))
    @assert capacity % callers == 0
    repeats = isread ? readrepeats : 1
    width = count ÷ callers
    if one_leaf
        @assert 64 % callers == 0 && count % 64 == 0
        shuffle!(rng, leaf_keys)
        keys = [repeat(leaf_keys[(w-1)*(64÷callers)+1:w*(64÷callers)],count÷64) for w in 1:callers]
    else
        keys = [requested[(w-1)*width+1:w*width] for w in 1:callers]
    end
    cache, readers = makecase(name, callers, capacity, domain)
    if isread
        if one_leaf
            extra = filter(key -> !(key in leaf_keys),requested)
            owned = [leaf_keys[(w-1)*(64÷callers)+1:w*(64÷callers)] for w in 1:callers]
        else
            extra = filter(key -> !(key in requested),leaf_keys)
            owned = keys
        end
        for w in 1:callers
            residents = [owned[w]; extra[1+fld((w-1)*length(extra),callers):fld(w*length(extra),callers)]]
            @assert length(residents) <= capacity ÷ callers
            consume(readers[w],residents,1)
        end
    else
        for w in 1:callers
            consume(readers[w], seeds[1+fld((w-1)*length(seeds),callers):fld(w*length(seeds),callers)], 1)
        end
    end
    if isread
        keys, repeats = read_workload(keys)
    end
    prepare = w -> !isread ? () -> begin
        tree_touch_queue!(readers[w])
        operation === Symbol("generate-existing") && tree_touch_empty!(readers[w],keys[w])
    end : () -> nothing
    measured = operation === Symbol("ready-leaf") ? ReadinessProbe.(readers) : readers
    result = run_sample(measured,keys,repeats,isread,prepare,inboxes,outboxes)
    if evict
        @assert all(key -> !isready(cache,key),seeds)
        quota = capacity ÷ callers
        @assert all(keyset -> all(key -> isready(cache,key),keyset[end-quota+1:end]),keys)
        @assert MemoizedArrays.resident_count(cache) == capacity
    else
        @assert all(key -> isready(cache,key),requested)
        @assert all(key -> isready(cache,key),seeds)
    end
    return result
end
