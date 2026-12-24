# Whether a run can be solved again, and what can be edited.

# Why this run can never be solved again as it was given, or `nothing`.
function _obstacle(a::SolutionAdapter)
    prob, rs = a.prob, a.resolving
    prob === nothing && return "the solution carries no problem: pass it, `inspect(prob, sol)`"
    prob isa SciMLBase.AbstractBVProblem && return "boundary value problems are not supported"
    prob isa SciMLBase.AbstractDEProblem || return "a $(nameof(typeof(prob))) cannot be solved again here"
    _lost_jumps(a) && return "the run comes from a jump problem, and a solution does not keep its jumps: pass it, `inspect(jump_prob, sol)`"
    rs.solver === nothing || return nothing
    algorithm_of(a) === nothing && return "the solution does not say which algorithm made it: pass `resolve = prob -> solve(prob, alg)`"
    rs.kwargs === nothing && _is_random(prob) && _solution_seed(a.sol) === nothing && _own_noise(prob) === nothing &&
        return "the run is random and its seed is not stored: pass it with `solve_kwargs = (; seed = ...)`, or `solve_kwargs = (;)` to go on with other noise"
    given = something(rs.kwargs, (;))
    haskey(given, :save_idxs) || haskey(prob.kwargs, :save_idxs) || saved_components(a) !== missing ||
        return "only some components were saved, and their start values do not tell which: pass `solve_kwargs = (; save_idxs = ...)`"
    return nothing
end
_own_noise(prob) = hasproperty(prob, :noise) ? prob.noise : nothing

"""
    resolve_availability(adapter) -> Availability

Whether a run can be solved again with other values. Options the caller gave are trusted; assumed
options must first pass `baseline_check`.
"""
resolve_availability(a::AbstractRunAdapter) = unavailable("only a saved solution of one run can be solved again")
function resolve_availability(a::SolutionAdapter)
    a = _root(a)
    why = _obstacle(a)
    why === nothing || return unavailable(why)
    _options_given(a) || baseline_passed(a) || return unavailable(
        a.resolving.baseline === nothing ? "the unchanged problem has not been solved again yet to check the assumed options" : a.resolving.baseline.message
    )
    return available()
end
_options_given(a::SolutionAdapter) = a.resolving.kwargs !== nothing || a.resolving.solver !== nothing

"""
    needs_baseline(adapter) -> Bool

Whether `baseline_check` runs before the run is solved with other values. Assumed options must pass it; given
ones are used in any case, and the page says when they do not give the run (a forgotten callback, or one that keeps
something from the first solve).
"""
needs_baseline(::AbstractRunAdapter) = false
function needs_baseline(a::SolutionAdapter)
    a = _root(a)
    return a.resolving.baseline === nothing && _obstacle(a) === nothing && (!_options_given(a) || _is_comparable(a))
end

# Other noise gives another run, whatever the options are.
_is_comparable(a::SolutionAdapter) = !_is_random(a.prob) || (a.resolving.solver === nothing && (_seed_is_known(a) || _own_noise(a.prob) !== nothing))

# Why the given options are doubtful, or `nothing`.
function _options_doubt(a::SolutionAdapter)
    a = _root(a)
    b = a.resolving.baseline
    return _options_given(a) && _is_comparable(a) && b !== nothing && !baseline_passed(a) ? b.message : nothing
end

# ---- what can be edited --------------------------------------------------------------------

"""
    resolve_symbols(adapter) -> Vector{SymbolDescriptor}

The tunable parameters and the scalar states whose initial value can be edited. They come from the
problem, so a run that saved only some components (`save_idxs`) lists all of them.
"""
function resolve_symbols(a::SolutionAdapter)
    a = _root(a)
    return get!(a.dense_cache, :resolve_symbols) do
        prob = _inner_problem(a.prob)
        n = length(_flat(_model_state(prob.u0)))
        filter(sciml_catalog(prob, prob.u0, _problem_p(prob))) do d
            (d.kind === :state ? !(d.key isa Integer && d.key > n) : d.kind === :parameter && d.tunable) && _value_in(prob, d) isa Real
        end
    end
end

function _state_index(prob, d::SymbolDescriptor)
    d.key isa Integer && return Int(d.key)
    i = SII.variable_index(prob, d.key)
    # labeled arrays give a label
    return i isa Integer ? Int(i) : findfirst(isequal(d.key), SII.variable_symbols(prob))::Int
end

function _value_in(prob, d::SymbolDescriptor)
    prob = _inner_problem(prob)
    d.kind === :parameter && return param_value(prob, prob.p, d.key)
    return prob.u0 isa Number ? prob.u0 : prob.u0[_state_index(prob, d)]
end

"""
    resolve_value(adapter, desc) -> Real

The parameter or initial value `desc` that this run was solved with.
"""
resolve_value(a::SolutionAdapter, d::SymbolDescriptor) = _value_in(a.prob, d)

const LOG_RANGE_RATIO = 1.0e3

"""
    resolve_range(adapter, desc) -> Vector{Float64}

Slider positions for a parameter or initial value of `resolve_symbols`: the bounds of the model
where it has them (evenly spaced in the logarithm when they are positive and at least a factor
$(Int(LOG_RANGE_RATIO)) apart), else a range around the value of the original run. Whole numbers stay whole.
"""
function resolve_range(a::SolutionAdapter, d::SymbolDescriptor)
    v = resolve_value(_root(a), d)
    ref = d.key isa ParamKey ? d.key.ref : d.key
    lo, hi = symbol_bounds(adapter_root(a), ref)
    natural = _param_range(Float64(v))
    vals = if !(lo <= v <= hi)               # bounds the model itself does not keep say nothing
        natural
    elseif lo > 0 && isfinite(hi) && hi / lo >= LOG_RANGE_RATIO
        r = exp.(range(log(lo), log(hi); length = length(natural)))
        r[1], r[end] = lo, hi
        r
    else
        lo_, hi_ = isfinite(lo) ? lo : min(natural[1], hi - abs(hi)), isfinite(hi) ? hi : max(natural[end], lo + abs(lo))
        lo_ < hi_ ? collect(range(lo_, hi_; length = length(natural))) : natural
    end
    return v isa Integer ? Float64.(unique(round.(vals))) : vals
end

# Values as `name => value` pairs; later ones win, and those of the original run are left out.
function _edit_events(a::SolutionAdapter, edits)
    root, cat = _root(a), resolve_symbols(a)
    prob = _inner_problem(root.prob)
    t0 = Float64(prob.tspan[1])
    wanted = Dict{Symbol, Any}()
    a.resolving.origin === nothing || foreach(((d, v),) -> wanted[d.name] = v, a.resolving.origin.edits)
    names = Set(d.name for d in cat)
    for (name, val) in (edits isa NamedTuple ? pairs(edits) : edits)
        nm = Symbol(name)
        val isa Real && isfinite(val) || throw(ArgumentError("$nm: the new value must be a finite number"))
        nm in names || throw(ArgumentError(any(d -> d.name === nm, inspectable_symbols(root)) ? "`$nm` cannot be edited" : "unknown parameter or initial value `$nm`"))
        wanted[nm] = val
    end
    out = AbstractProvenanceEvent[]
    for d in cat
        haskey(wanted, d.name) || continue
        old = _value_in(prob, d)
        new = _as_type_of(old, wanted[d.name], d, prob)
        old == new && continue
        push!(
            out, d.kind === :parameter ? ParameterEdit(t0, d, old, new) :
                StateEdit(t0, [_state_index(prob, d)], [old], [new], "$(d.label)($(_fmt(t0))) $(_fmt(old)) → $(_fmt(new))")
        )
    end
    return out
end

# A vector of whole numbers becomes one of floats, except where the state counts something.
function _as_type_of(old, val, d::SymbolDescriptor, prob)
    old isa Integer || return convert(typeof(old), val)
    isinteger(val) && return convert(typeof(old), val)
    values_ = d.kind === :state ? prob.u0 : prob.p
    values_ isa AbstractVector{<:Integer} && !(prob isa SciMLBase.AbstractDiscreteProblem) && return Float64(val)
    throw(ArgumentError("$(d.label) is a whole number in this model, got $val"))
end
