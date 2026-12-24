# How closely the exported code of an item reproduces what the inspector shows.

"""
    FaithLevel

Ordered from best to worst:

- `Exact`: re-running the exported code recomputes the same trajectory, up to solver
  tolerance and rounding (bitwise equality is not claimed);
- `AssumedOptions`: the code recomputes the trajectory shown, but its solver options are a guess that the original run
  supports, so with the options of the user the trajectory itself could be another one;
- `Unverified`: the code solves the same problem, but settings the run may have used (tolerances,
  callbacks) are unknown, so it can differ;
- `SameDistribution`: the code draws from the same probability distribution, with other noise;
- `FromTime`: the code reproduces the run only from a given time on;
- `NotReproducible`: the code does not reproduce the run.
"""
@enum FaithLevel Exact AssumedOptions Unverified SameDistribution FromTime NotReproducible
foreach(l -> @eval(@doc "See `FaithLevel`." $(Symbol(l))), instances(FaithLevel))

"""
    Faithfulness(level; from_t = nothing, caveats = String[])

A `FaithLevel` with its conditions. `from_t` is required for `FromTime`.
"""
struct Faithfulness
    level::FaithLevel
    from_t::Union{Nothing, Float64}
    caveats::Vector{String}
end
function Faithfulness(level::FaithLevel; from_t::Union{Nothing, Real} = nothing, caveats = String[])
    (level === FromTime) == (from_t !== nothing) ||
        throw(ArgumentError("`from_t` is required for FromTime and only allowed there"))
    return Faithfulness(level, from_t === nothing ? nothing : Float64(from_t), String[string(c) for c in caveats])
end

Base.:(==)(a::Faithfulness, b::Faithfulness) = a.level === b.level && a.from_t == b.from_t && a.caveats == b.caveats
Base.hash(f::Faithfulness, h::UInt) = hash((f.level, f.from_t, f.caveats), h)

"""
    combine(a::Faithfulness, b::Faithfulness, ...) -> Faithfulness

The worst level wins, caveats accumulate, and of two `FromTime` levels the later time holds.
"""
function combine(a::Faithfulness, b::Faithfulness)
    level = max(a.level, b.level)
    from_t = level === FromTime ? maximum(f.from_t for f in (a, b) if f.level === FromTime) : nothing
    return Faithfulness(level, from_t, unique(vcat(a.caveats, b.caveats)))
end
combine(a::Faithfulness, rest::Faithfulness...) = foldl(combine, rest; init = a)

"""
    faith_label(f) -> String

Badge text.
"""
function faith_label(f::Faithfulness)
    f.level === Exact && return "Exact"
    f.level === AssumedOptions && return "Assumed options"
    f.level === Unverified && return "Unverified"
    f.level === SameDistribution && return "Same distribution"
    f.level === FromTime && return "From t = $(_fmt(f.from_t))"
    return "Not reproducible"
end
