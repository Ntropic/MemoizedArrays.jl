# Benchmarks

MemoizedArrays 0.2.0 on Julia 1.13.4, Ryzen 9 7950X. Times are median wall-clock **ns/request**
over 15 rounds unless noted. The eight-caller column divides elapsed time on eight pinned
cores by total requests. Each LRU caller has its own queue. Runs use `likely_repeat=false`
and 8 × 8 tree leaves with `cache_last_leaf=true` unless specified.

## Warm reads and cold fills

Reads cycle through cached coordinates for 128 passes. Fills generate 32,768 values in an
empty cache. Each request consumes one element of a prebuilt 4 × 4 matrix. Flat maps use
one dimension. Trees read from the central 8 × 8 leaf and fill across a 512 × 512 domain.

| Map | Cache | Read · serial | Read · 8 callers | Fill · serial | Fill · 8 callers |
|---|---|---:|---:|---:|---:|
| `ArrayMap` | `MemoizedArray` | 0.747 | 0.0827 | 4.96 | 0.479 |
| `ArrayMap` | `LRUMemoizedArray` | 2.6 | 0.422 | 3.79 | 1.07 |
| `ExpandingArrayMap` | `MemoizedArray` | 1.26 | 0.158 | 4.91 | 0.713 |
| `ExpandingArrayMap` | `LRUMemoizedArray` | 3.63 | 0.573 | 4.76 | 1.71 |
| `DictMap` | `MemoizedArray` | 2.63 | 0.428 | 23.4 | 20.4 |
| `DictMap` | `LRUMemoizedArray` | 4.83 | 1.05 | 22.2 | 24 |
| `RadixMap` | `MemoizedArray` | 5.01 | 0.815 | 29.5 | 7.35 |
| `RadixMap` | `LRUMemoizedArray` | 6.97 | 0.778 | 34.2 | 14.8 |
| `SubtreeRadixMap` | `MemoizedArray` | 1.69 | 0.328 | 24.8 | 7.35 |
| `SubtreeRadixMap` | `LRUMemoizedArray` | 3.32 | 0.706 | 38.5 | 14.7 |

## Consecutive reads of the same coordinate

One pinned caller, concurrent LRU, unbounded 2D `SubtreeRadixMap`, capacity 4,096,
8 × 8 leaves, `cache_last_leaf=true`. Enabling `likely_repeat` checks the newest queue
entry first. Ranges show the medians of two 35-round runs with 262,144 warm reads per round.

| Warm access pattern | `likely_repeat=false` | `likely_repeat=true` |
|---|---:|---:|
| Repeat one coordinate | 2.93–2.94 | 1.33 |
| Four consecutive reads per coordinate in one leaf | 3.10–3.15 | 2.03–2.06 |
| Cycle through 64 coordinates in one leaf | 3.84–3.86 | 4.19–4.20 |
| Cycle through 4,096 coordinates across leaves | 5.04–5.41 | 5.25–5.26 |

## Run locally

Run the default fixed-array benchmarks from the project root.

```sh
julia --project=. -t 8 benchmark.jl
```

Use `QUEUE_CASES` and `QUEUE_OPERATIONS` to select workloads.
