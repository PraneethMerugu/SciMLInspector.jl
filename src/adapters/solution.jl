# Built-in adapter for saved trajectories: ODE/SDE/RODE/DAE/DDE solutions and `(prob, sol)`.

"""
    ResolveSettings(solve_kwargs = nothing, solver = nothing)

How to solve a saved run again: the keywords that were given to `solve`, or a function
`prob -> sol`. A solution stores neither, so with none of them the options are assumed and first
checked against the run (`baseline_check`, which keeps its result here). The sessions of one
view share these settings.
"""
mutable struct ResolveSettings
    const kwargs::Union{Nothing, NamedTuple}
    const solver::Any                 # `prob -> sol`, or `nothing`
    const seed::UInt64                # noise of the new solves when the run's own seed is unknown
    const lock::ReentrantLock
    pristine::Any                     # private copy of the problem and the keywords, made on first use
    baseline::Any                     # `nothing` or a `BaselineResult`
    steps::Symbol                     # how evenly spaced steps came about, as the check found (`_inferred_options`)
    origin::Any                       # `nothing` or, for a run that was solved again, `(; adapter, edits)`
end
function ResolveSettings(solve_kwargs = nothing, solver = nothing; origin = nothing)
    solve_kwargs === nothing || solver === nothing ||
        throw(ArgumentError("pass `solve_kwargs` or `resolve`, not both: a function gives its own keywords to `solve`"))
    kw = solve_kwargs === nothing ? nothing : NamedTuple(solve_kwargs)
    return ResolveSettings(kw, solver, rand(RandomDevice(), UInt64(1):UInt64(typemax(UInt32))), ReentrantLock(), nothing, nothing, :unknown, origin)
end

"""
    SolutionAdapter(sol; prob = sol.prob, invariants = String[], resolving = ResolveSettings())

Adapter over any `SciMLBase.AbstractTimeseriesSolution`. Symbols come from SII when the
problem is symbolic (`SymbolCache`, ModelingToolkit), otherwise states are `u[i]` and
parameters `p[i]` (vector `p`) or the field names of a `NamedTuple` `p`. Array-valued states
become a single `:field` symbol rendered by `FieldSliceCanvas`.

`invariants` are SafeExpr strings (for example `"x + y"`) whose drift from the first frame
is reported by `sciml_diagnostics`. `resolving` says how the run is solved again
(`ResolveSettings`).
"""
mutable struct SolutionAdapter{S, P} <: AbstractRunAdapter
    sol::S
    prob::P
    catalog::Vector{SymbolDescriptor}
    field::Bool
    invariants::Vector{String}
    scan::Union{Nothing, Tuple{Int, Int}}  # cached (first non-finite frame, count)
    dense_cache::Dict{Any, Any}            # drawing grid and interpolated series (see `dense_values`)
    resolving::ResolveSettings
end

function SolutionAdapter(sol::SciMLBase.AbstractTimeseriesSolution; prob = sol.prob, invariants = String[], resolving::ResolveSettings = ResolveSettings())
    isempty(sol.u) && throw(ArgumentError("SolutionAdapter: solution has no saved states"))
    u0 = first(sol.u)
    p = attempt(() -> SII.parameter_values(sol), _problem_p(prob), "the parameters of the solution")
    a = SolutionAdapter(sol, prob, SymbolDescriptor[], false, String[string(s) for s in invariants], nothing, Dict{Any, Any}(), resolving)
    a.catalog = _name_real_parts(_saved_catalog(a, sciml_catalog(sol, u0, p)), u0)
    a.field = any(d -> d.kind === :field, a.catalog)
    return a
end

# ---- runs that hold only a part of the state (`save_idxs`) ----

"""
    saved_components(adapter) -> Union{Nothing, Missing, Int, Vector{Int}}

The positions in the full state of what a run saved, in its order: `nothing` when it saved everything in order, a number
when its states are plain numbers, `missing` when it is not known which part it is.
"""
function saved_components(a::SolutionAdapter)
    return get!(a.dense_cache, :saved_components) do
        # a run that was solved again saved what the first one did
        root = _root(a)
        root === a ? _find_saved_components(a) : saved_components(root)
    end
end

function _find_saved_components(a::SolutionAdapter)
    a.prob === nothing && return nothing
    prob, u = _inner_problem(a.prob), first(a.sol.u)
    full = _problem_u0(prob)
    full isa AbstractArray && u isa Union{Number, AbstractArray} || return nothing
    given(kws) = kws === nothing ? nothing : get(kws, :save_idxs, nothing)
    at = _component_numbers(prob, something(given(a.resolving.kwargs), given(prob.kwargs), given(a.prob.kwargs), Some(nothing)))
    fits(at) = at isa Integer ? u isa Number : at isa Vector && u isa AbstractArray && length(at) == length(u)
    fits(at) || (at = _subsystem_components(a.sol, u))
    fits(at) || (at = length(_flat(u)) == length(full) ? _reordered(a, full, u) : _saved_components(a))
    return at isa Vector && at == eachindex(vec(full)) ? nothing : at
end

_component_numbers(prob, i::Integer) = Int(i)
_component_numbers(prob, idxs::AbstractVector{<:Integer}) = collect(Int, idxs)
_component_numbers(prob, ::Union{Nothing, Colon}) = nothing
function _component_numbers(prob, idxs)
    number(x) = x isa Integer ? Int(x) : Int(SII.variable_index(prob, x))
    return attempt(nothing, "the numbers of the saved states") do
        idxs isa Union{AbstractArray, Tuple} ? Int[number(x) for i in idxs for x in (i isa AbstractArray ? i : (i,))] : number(idxs)
    end
end

# Solutions of symbolic problems know their part. For a single number the entry may be `1 => index` or `index => 1`.
function _subsystem_components(sol, u)
    s = SciMLBase.get_saved_subsystem(sol)
    s === nothing && return nothing
    u isa Number && return length(s.state_map) == 1 ? maximum(only(s.state_map)) : nothing
    return SciMLBase.get_saved_state_idxs(s)
end

# All components, but in another order: seen by their start values.
function _reordered(a::SolutionAdapter, full, u)
    (u isa AbstractVector && a.sol.t[1] == _inner_problem(a.prob).tspan[1] && u != vec(full) && allunique(full)) || return nothing
    at = Int[something(findfirst(==(x), vec(full)), 0) for x in u]
    return isperm(at) ? at : nothing
end

# Where component `k` of the full state is in the saved one, or `nothing`.
function _saved_position(a::SolutionAdapter, k::Integer)
    at = saved_components(a)
    (at === nothing || at === missing) && return Int(k)
    return at isa Integer ? (at == k ? 1 : nothing) : findfirst(==(k), at)
end
_is_part(a::SolutionAdapter) = (at = saved_components(a); at isa Integer || at isa Vector)

# The value of a state from the saved states alone. NaN when it was not saved, where a symbolic solution would give its start
# value.
function _saved_state(a::SolutionAdapter, d::SymbolDescriptor, u)
    j = _saved_position(a, something(state_component_index(a, d), 0))
    return j === nothing ? NaN : u[j]
end

# The catalog of a run with only a part of the state: plain states are named by their position in the full state (`saved[i]`
# where that is not known), and what was not saved, or depends on it, is left out.
function _saved_catalog(a::SolutionAdapter, cat::Vector{SymbolDescriptor})
    at = saved_components(a)
    at === nothing && return cat
    part(k) = SymbolDescriptor(Symbol("saved[$k]"), k, :state; description = "Number $k of the saved states. Which states were saved is not known: pass `solve_kwargs = (; save_idxs = ...)`.")
    at === missing && return [d.kind === :state && d.key isa Integer ? part(d.key) : d for d in cat]
    out = SymbolDescriptor[]
    for d in cat
        if d.kind === :state && d.key isa Integer
            k = at isa Integer ? at : at[d.key]
            push!(out, SymbolDescriptor(Symbol("u[$k]"), k, :state))
        elseif d.kind === :state
            _saved_position(a, something(state_component_index(a, d), 0)) === nothing || push!(out, d)
        elseif d.kind !== :observed || _is_known(a, d, at)
            push!(out, d)
        end
    end
    return unique(d -> d.name, out)
end

# Whether an observed quantity is the same whatever the states are that were not saved.
function _is_known(a::SolutionAdapter, d::SymbolDescriptor, at)
    full = _problem_u0(_inner_problem(a.prob))
    eltype(full) <: AbstractFloat || return false
    rest = setdiff(eachindex(vec(full)), at)
    return try
        values_ = map((NaN, -1.0e3, 1.0e3)) do x
            u = copy(full)
            u[rest] .= x
            SII.getsym(a.sol, d.key)(SII.ProblemState(; u, p = parameters_of(a), t = a.sol.t[1]))
        end
        !isnan(values_[1]) && allequal(values_)
    catch e
        e isa InterruptException && rethrow()
        false
    end
end

frame_count(a::SolutionAdapter) = length(a.sol.t)
run_times(a::SolutionAdapter) = a.sol.t
inspectable_symbols(a::SolutionAdapter) = a.catalog
problem_of(a::SolutionAdapter) = a.prob
state_at(a::SolutionAdapter, i::Integer) = a.sol.u[i]
parameters_of(a::SolutionAdapter) = SII.parameter_values(a.sol)
parameters_at(a::AbstractRunAdapter, ::Integer) = parameters_of(a)
# The state a run began with, and the value of a symbol there. A live run may have dropped that frame.
start_frame(a::AbstractRunAdapter) = (; t = run_times(a)[1], u = state_at(a, 1), p = parameters_at(a, 1))
start_value(a::AbstractRunAdapter, d::SymbolDescriptor) = evaluate_symbol(a, d, 1)
index_provider(a::SolutionAdapter) = a.sol
is_field(a::SolutionAdapter) = a.field

function evaluate_symbol(a::SolutionAdapter, d::SymbolDescriptor, i::Integer; entity = nothing)
    sol = a.sol
    k = d.kind
    if k === :independent
        return sol.t[i]
    elseif k === :state && _is_part(a)
        return _saved_state(a, d, sol.u[i])
    elseif (k === :state || k === :observed) && !(d.key isa Integer)
        return SII.getsym(sol, d.key)(sol, i)
    elseif k === :parameter && d.key.mode === :sii
        return SII.getp(sol, d.key.ref)(sol)
    end
    return value_from_snapshot(sol, d, sol.u[i], parameters_of(a), sol.t[i])
end

"""
    symbol_series(adapter, desc) -> Vector{Float64}

`desc` evaluated at every frame (scalar symbols only).
"""
function symbol_series(a::AbstractRunAdapter, d::SymbolDescriptor)
    n = frame_count(a)
    return Float64[_scalar_float(evaluate_scalar(a, d, i)) for i in 1:n]
end

function symbol_series(a::SolutionAdapter, d::SymbolDescriptor)
    if d.kind === :state && _is_part(a)
        j = _saved_position(a, something(state_component_index(a, d), 0))
        return Float64[j === nothing ? NaN : _scalar_float(u[j]) for u in a.sol.u]
    elseif (d.kind === :state || d.kind === :observed) && !(d.key isa Integer)
        return _scalar_float.(SII.getsym(a.sol, d.key)(a.sol))
    elseif d.kind === :independent
        return Float64.(a.sol.t)
    end
    return Float64[_scalar_float(evaluate_scalar(a, d, i)) for i in 1:frame_count(a)]
end

# Only solutions whose interpolant carries more than the saved points: dense ODE/DAE output.
# Stochastic solutions interpolate linearly, so refining would only redraw the same polyline.
_interpolates(sol) =
    hasproperty(sol, :dense) && sol.dense === true && !(sol isa SciMLBase.AbstractRODESolution)

function dense_values(a::SolutionAdapter, d::SymbolDescriptor, ts::AbstractVector{<:Real})
    (_interpolates(a.sol) && !a.field) || return nothing
    d.kind === :independent && return Float64.(ts)
    d.kind in (:state, :observed) || return nothing
    idxs = d.key
    if _is_part(a)
        # the interpolant numbers what was saved, and does not know how to compute the rest from it
        d.kind === :state && (idxs = _saved_position(a, something(state_component_index(a, d), 0)))
        (d.kind === :state && idxs !== nothing) || return nothing
    end
    return get!(a.dense_cache, (d.key, length(ts), first(ts), last(ts))) do
        try
            r = first(a.sol.u) isa Number ? a.sol(ts) : a.sol(ts; idxs)
            vals = r isa AbstractVector{<:Real} ? r : r.u   # DiffEqArray of scalars
            out = Float64[_scalar_float(v) for v in vals]
            length(out) == length(ts) ? out : nothing
        catch e
            e isa InterruptException && rethrow()
            nothing
        end
    end
end

function stats_of(a::SolutionAdapter)
    return hasproperty(a.sol, :stats) ? a.sol.stats : nothing
end
retcode_of(a::SolutionAdapter) = a.sol.retcode
algorithm_of(a::SolutionAdapter) = hasproperty(a.sol, :alg) ? a.sol.alg : nothing

interpolation_kind(a::SolutionAdapter) = _piecewise_constant(a.sol, a.prob) ? :previous : _interpolates(a.sol) ? :dense : :linear

# Jump and discrete processes hold their value between recorded times.
_piecewise_constant(sol, prob) =
    prob isa SciMLBase.AbstractDiscreteProblem ||
    (prob isa SciMLBase.AbstractJumpProblem && _piecewise_constant(nothing, prob.prob)) ||
    (hasproperty(sol, :interp) && sol.interp isa SciMLBase.ConstantInterpolation)
