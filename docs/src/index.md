```@raw html
<h1 class="package-title">
  <img class="package-logo-light" src="assets/logo-light.svg" alt="MemoizedArrays.jl" width="364">
  <img class="package-logo-dark" src="assets/logo-dark.svg" alt="MemoizedArrays.jl" width="364">
</h1>
```

```@meta
DocTestSetup = :(using MemoizedArrays)
```

**Compute array elements when you need them, and reuse the results.**

- Avoid repeating expensive computations.
- Generate only the coordinates you access.
- Limit memory usage via LRU eviction.
- Concurrently access and generate values.

## Install

```julia
using Pkg
Pkg.add("MemoizedArrays")
```

## Core idea

- The **generator** computes a value from its coordinates.
- The **map** locates and stores cache entries.
- The **cache** manages generation, retention, and concurrent access.

```@raw html
<iframe src="assets/overview.html" title="Cache and map choices"
    style="display: block; width: 100%; border: 0; background: transparent;"></iframe>
```

## Basic usage

```julia
using MemoizedArrays

value_at(i, j) = sin(i) * cos(j)
values = MemoizedArray(value_at, ArrayMap{Float64}((100, 100)))

values[2, 3]  # Compute on first access.
values[2, 3]  # Reuses the stored result.
```

[User guide](guide.md) · [API reference](api.md) · [Benchmarks](benchmarks.md)
