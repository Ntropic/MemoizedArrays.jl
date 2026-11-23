# Caches

```@meta
CurrentModule = MemoizedArrays
```

## Constructors

```@docs
MemoizedArray
LRUMemoizedArray
```

Concurrent LRU caches also retain generation failures outside `capacity`, one per failing coordinate.
For measured `likely_repeat` costs, see the [repeated-coordinate benchmarks](../benchmarks.md#Consecutive-reads-of-the-same-coordinate).

## Queue handles

```@docs
queue_handle
queue_handles
with_queue
```

Each queue stores one position per pool entry, using two bytes for quotas up to 65,535 and four bytes above that.
See the [concurrent LRU guide](../guide.md#Concurrent-LRUMemoizedArray).
