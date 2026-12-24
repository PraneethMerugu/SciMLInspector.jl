# `idxs`: what a plot shows, in the words of SciML's own plot recipes. A specification is plain data (names,
# state indices, `0` for time, expression strings), so a spec prints as code; `resolve_idx` finds the
# descriptor it stands for in a run.

_idx(s::Symbol) = s
_idx(s::AbstractString) = String(s)
_idx(n::Integer) = n >= 0 ? Int(n) : throw(ArgumentError("an index in `idxs` is 0 for time or the number of a state; got $n"))
_idx(x::Union{Tuple, AbstractArray, Function, Nothing}) = throw(ArgumentError("`idxs` takes names, state indices, 0 for time and expression strings; got $(repr(x))"))
_idx(x) = _sym_name(x)        # a symbolic variable: the spec keeps its name

_is_time(i) = i === 0 || i === :t

# Axes of a phase portrait: a tuple of two or three, or `nothing` for the run's defaults.
_axis_idxs(::Nothing) = nothing
function _axis_idxs(idxs::Tuple)
    length(idxs) in (2, 3) || throw(ArgumentError("a phase portrait needs 2 or 3 axes, got $(length(idxs))"))
    return map(_idx, idxs)
end
_axis_idxs(idxs::AbstractVector) = throw(ArgumentError("a vector in `idxs` means several curves against time; for the axes of a phase portrait use a tuple: idxs = $(repr(Tuple(idxs)))"))
_axis_idxs(idxs) = throw(ArgumentError("a phase portrait needs a tuple of 2 or 3 axes in `idxs`; got $(repr(idxs))"))

# Series against time: a vector, or `nothing` for the run's defaults. `(0, :x)` is `:x` against time.
_series_idxs(::Nothing) = nothing
_series_idxs(idxs) = Union{Symbol, Int, String}[_series_idx(idxs)]
_series_idxs(idxs::AbstractVector) = Union{Symbol, Int, String}[_series_idx(i) for i in idxs]      # none: only what is selected
_series_idx(i) = _idx(i)
_series_idx(i::Tuple) = length(i) == 2 && _is_time(_idx(i[1])) ? _idx(i[2]) :
    throw(ArgumentError("$(repr(i)) are the axes of a phase portrait: use PhaseSpec(; idxs = $(repr(i))), or a vector for several curves against time"))

"""
    resolve_idx(adapter, idx) -> SymbolDescriptor

The quantity of a run that an entry of `idxs` stands for: a `Symbol` names it, an integer is the index of
a state, `0` is time, and a `String` is a name or a safe expression such as `"x + y"`.
"""
function resolve_idx(a::AbstractRunAdapter, name::Symbol)
    cat = inspectable_symbols(a)
    i = findfirst(d -> d.name === name, cat)
    i === nothing || return cat[i]
    _is_unsaved(a, name) && throw(ArgumentError("`$name` was not saved (`save_idxs`)"))
    known = join(Iterators.take((d.name for d in cat), 12), ", ") * (length(cat) > 12 ? ", …" : "")
    throw(ArgumentError("unknown name `$name` in `idxs`; available: $known"))
end
function resolve_idx(a::AbstractRunAdapter, n::Integer)
    cat = inspectable_symbols(a)
    if n == 0
        i = findfirst(d -> d.kind === :independent, cat)
        return i === nothing ? SymbolDescriptor(Symbol(time_label(a)), :t, :independent) : cat[i]
    end
    i = findfirst(d -> d.kind in (:state, :element) && _state_number(a, d) == n, cat)
    i === nothing && throw(ArgumentError(a isa SolutionAdapter && _is_part(a) ? "state number $n was not saved (`save_idxs`)" : "the run has no scalar state number $n"))
    return cat[i]
end
function resolve_idx(a::AbstractRunAdapter, s::AbstractString)
    any(d -> d.name === Symbol(s), inspectable_symbols(a)) && return resolve_idx(a, Symbol(s))
    c = compile_symbolic_expr(a, s)
    d = SymbolDescriptor(Symbol(c.source), c, :expr)
    a isa EnsembleAdapter || evaluate_scalar(a, d, 1) isa Real || throw(ArgumentError("`$s` in `idxs` is not a single number at every time"))
    return d
end

_is_unsaved(::AbstractRunAdapter, ::Symbol) = false
_is_unsaved(a::SolutionAdapter, name::Symbol) =
    _is_part(a) && (p = _inner_problem(a.prob); any(d -> d.name === name, sciml_catalog(p, p.u0, _problem_p(p))))

_state_number(a, d::SymbolDescriptor) = d.key isa Integer ? Int(d.key) : state_component_index(a, d)

# What a spec writes for a descriptor.
_idx_of(d::SymbolDescriptor) = d.kind === :independent ? 0 : d.kind === :expr ? String(d.name) : d.name

# Expressions with the same text over the same symbols are the same quantity.
Base.:(==)(a::CompiledExpr, b::CompiledExpr) = a.source == b.source && a.used == b.used
Base.hash(c::CompiledExpr, h::UInt) = hash(c.source, hash(:CompiledExpr, h))

"""
    evaluate_scalar(adapter, desc, frame)

[`evaluate_symbol`](@ref), and for a descriptor made from an expression in `idxs` its value.
"""
evaluate_scalar(a::AbstractRunAdapter, d::SymbolDescriptor, i::Integer) =
    d.kind === :expr ? evaluate_expr(a, d.key::CompiledExpr, i) : evaluate_symbol(a, d, i)
