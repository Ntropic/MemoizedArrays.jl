# Maps

```@meta
CurrentModule = MemoizedArrays
```

Map constructors take the element type `T` and a domain. Each cache allocates its own storage from that configuration.

## ArrayMap

```@docs
ArrayMap
```

## ExpandingArrayMap

```@docs
ExpandingArrayMap
```

See the [expansion guide](../guide.md#ExpandingArrayMap).

## Tree maps

```@docs
RadixMap
SubtreeRadixMap
```

See the [radix map guide](../guide.md#RadixMap).

## DictMap

```@docs
DictMap
```

## Domains

A domain is a tuple or vector of axes; mixed axis forms are allowed.

- Integer length `n` → coordinates `1:n`.
- Integer unit range → its given inclusive bounds.
- `:` → every signed `Int` coordinate; `unbound(N)` gives N such axes.
- `()` → a zero-dimensional domain.
- Fixed and expanding array maps require finite domains; expansion keeps lower bounds fixed.

```@docs
unbound
isunbound
```
