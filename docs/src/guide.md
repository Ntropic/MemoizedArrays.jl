# User guide

```@meta
CurrentModule = MemoizedArrays
```

### MemoizedArray

`ArrayMap` stores values in a fixed, finite domain. `MemoizedArray` retains each generated value.

```@example basic
using MemoizedArrays # hide
generator(i, j) = i + j;
values = MemoizedArray(generator, ArrayMap{Int}((100, 100)));
values[2, 3]
```
Seed a coordinate before reading a value that depends on it.

```@example recursive
using MemoizedArrays # hide
values = MemoizedArray(ArrayMap{Int}((8,))) do i
    values[i - 1] + 1
end;
values[1] = 1;
values[8]
```

If a nested generator allocates on warm reads, capturing a dependency in a concretely typed `Ref` can help.

### LRUMemoizedArray

Reading coordinate 1 again makes it the most recent entry. Reading 3 then evicts 2.

```@example lru
using MemoizedArrays # hide
values = LRUMemoizedArray(identity, ArrayMap{Int}((10,)); capacity=2);
values[1], values[2], values[1], values[3]
```

```@example lru
isready(values, 2)
```

#### Pinned starting values

```@example pinned
using MemoizedArrays # hide
values = LRUMemoizedArray(ArrayMap{Int}((8,)); capacity=2) do i
    values[i - 1] + 1
end;
values[1] = 1;
values[8], values[1]
```

The seed stays pinned outside `capacity`. Serial assignment can replace generated values.
Concurrent assignment uses a queue handle and requires an empty or pinned coordinate.
Keep generator dependencies acyclic.

### ExpandingArrayMap

A request above an upper bound grows the array in steps of `increment`.

![An expanding array map copies existing values into a larger grid and generates only the requested new value](assets/expanding-array-map.svg)

```@example expanding
using MemoizedArrays # hide
values = MemoizedArray(+, ExpandingArrayMap{Int}((3, 3); increment=2));
values[5, 2]
```

```@example expanding
size(values)
```

### RadixMap

`RadixMap` allocates branches and leaves as coordinates are requested.

![A radix lookup follows selected slots through branch arrays into a leaf array, with dots indicating further levels above](assets/radix-slots.svg)

```@example radix
using MemoizedArrays # hide
values = MemoizedArray(tuple, RadixMap{Tuple{Int,Int}}(unbound(2); block_shape=(8, 8)));
values[-200, 300]
```

Use `SubtreeRadixMap` when requests cluster near zero.

```@example subtree
using MemoizedArrays # hide
values = MemoizedArray(tuple, SubtreeRadixMap{Tuple{Int,Int}}(unbound(2); block_shape=(8, 8)));
values[0, -1]
```

### DictMap

```@example dict
using MemoizedArrays # hide
values = LRUMemoizedArray(identity, DictMap{Int}(unbound(1)); capacity=512);
values[-20]
```

### Concurrent MemoizedArray

Set `concurrent=true` to share a cache between tasks.

```julia
values = MemoizedArray(i -> fill(Float64(i), 4, 4),
    ArrayMap{Matrix{Float64}}((1000,)); concurrent=true)
tasks = [Threads.@spawn values[7] for _ in 1:4]
fetch.(tasks)
```

Concurrent requests for the same missing coordinate share one generation.

### Concurrent LRUMemoizedArray

Give each active caller its own queue. The queue count must divide `capacity`.

```@raw html
<iframe src="assets/lru-animation.html" title="LRU access and eviction animation"
    style="display:block; width:100%; height:440px; border:0; background:transparent;"></iframe>
```

```julia
n = Threads.nthreads(:default)
values = LRUMemoizedArray(identity, ArrayMap{Int}((1000,));
     capacity=128*n, concurrent=true, queues=n)
handles = queue_handles(values)
tasks = [Threads.@spawn sum(handles[q][i] for i in 1:100) for q in 1:n]
fetch.(tasks)
```

Use `with_queue` to claim a queue for a block. It releases the queue when the block exits.

```julia
tasks = [
    Threads.@spawn begin
        with_queue(values) do caller
            [sum(caller[i] for i in 1:100) for run in 1:100]
        end
    end for _ in 1:n
]
fetch.(tasks)
```

Use one queue selection method at a time on a shared cache.
