# Plan and run: solve again with other values.

"""
    ResolvePlan(adapter, parent, symbols, edits, options, assumed, notes)

What [`resolve_run`](@ref) will do: solve the run of `adapter` again with `edits` (a vector of
`ParameterEdit` and `StateEdit` at the start) and the solver keywords `options`.
`symbols` are its `resolve_symbols`.
`assumed` says that the caller gave no options. `notes` are for the reader.
"""
struct ResolvePlan
    adapter::SolutionAdapter
    parent::Symbol
    symbols::Vector{SymbolDescriptor}
    edits::Vector{AbstractProvenanceEvent}
    options::NamedTuple
    assumed::Bool
    notes::Vector{String}
end

"""
    plan_resolve(adapter, edits; parent = :A) -> ResolvePlan

Check edits, given as `name => value` pairs or a `NamedTuple` of parameters and initial values, without
solving. For a run that was itself solved again, `edits` come on top of its own, and the plan
starts from the original run. Throws an `ArgumentError` with a readable reason.
"""
function plan_resolve(a::SolutionAdapter, edits; parent::Symbol = :A)
    av = resolve_availability(a)
    av.ok || throw(ArgumentError(av.reason))
    evs, root = _edit_events(a, edits), _root(a)
    return ResolvePlan(root, parent, resolve_symbols(root), evs, _solve_options(root), !_options_given(root), _resolve_notes(root, evs))
end

const ASSUMED_OPTIONS = "assumed options: they give the unchanged run, but a solution does not store its own, so a callback, tolerance or step limit that made no difference there is unknown"

function _resolve_notes(a::SolutionAdapter, evs)
    notes, prob = String[], a.prob
    _options_given(a) || push!(notes, ASSUMED_OPTIONS)
    guess = _inferred_options(a)
    haskey(guess, :adaptive) && push!(notes, "fixed steps of $(_fmt(guess.dt)) are assumed, because the saved ones are even")
    haskey(guess, :tstops) && push!(notes, "the solver is assumed to have stopped at every saved time")
    doubt = _options_doubt(a)
    doubt === nothing || push!(notes, "with the given options, $doubt")
    if _is_random(prob) && a.resolving.solver === nothing
        push!(
            notes, _own_noise(prob) !== nothing ? "the noise given with the problem is used again" : _seed_is_known(a) ? (
                    !(prob isa SciMLBase.AbstractJumpProblem) && !_is_adaptive(algorithm_of(a)) ? "same seed and the same noise" :
                    "same seed, but the noise still changes with the steps the solver takes"
                ) : "the seed of the run is unknown: every new solve uses the same other noise"
        )
    end
    if _is_dde(prob)
        lags = hasproperty(prob, :constant_lags) ? prob.constant_lags : nothing
        lags !== nothing && !isempty(lags) && any(e -> e isa ParameterEdit, evs) &&
            push!(notes, "constant_lags stay $(join(_fmt.(lags), ", ")): if an edited parameter is a delay, its discontinuities are found by error control only")
        any(e -> e isa StateEdit, evs) && push!(notes, "the history before the start is unchanged")
    end
    return notes
end
_seed_is_known(a::SolutionAdapter) = _solution_seed(a.sol) !== nothing || haskey(something(a.resolving.kwargs, (;)), :seed)

"""
    ResolveOutcome(status, adapter, message, notes, duration, plan)

How a solve ended:

- `:done`: `adapter` holds the new run. A run that a callback of the model ended early is done too, and a
  note says so;
- `:rejected`: an edited value did not hold, because the model sets it itself;
- `:failed`: an error, or a return code of failure. Then `adapter` holds the part that was solved, if any;
- `:cancelled` and `:timeout`: stopped by the `StopSignal`.

`message` says why it is not `:done`; `duration` is in seconds.
"""
struct ResolveOutcome
    status::Symbol
    adapter::Union{Nothing, SolutionAdapter}
    message::String
    notes::Vector{String}
    duration::Float64
    plan::Union{Nothing, ResolvePlan}
end

"""
    resolve_run(plan; signal = StopSignal()) -> ResolveOutcome

Solve again as planned, on the calling task. Never throws for a solve that fails. A plan without edits
returns the original run.
"""
function resolve_run(plan::ResolvePlan; signal::StopSignal = StopSignal())
    a, t0 = plan.adapter, time()
    finish(status, message = ""; adapter = nothing, notes = plan.notes) = ResolveOutcome(status, adapter, message, notes, time() - t0, plan)
    isempty(plan.edits) && return finish(:done; adapter = a)
    stopped() = signal.fired === :cancelled ? finish(:cancelled, "stopped") : finish(:timeout, "stopped after $(_fmt(time() - t0)) s, the time limit")
    try
        prob, given = _fresh_inputs(a)
        prob = _edited_problem(prob, plan)
        _check!(signal) && return stopped()
        extra = (;)
        # callbacks may change the problem while it is solved, so the run keeps another copy
        solve_with(extra) = ((used, options) = deepcopy((prob, merge(plan.options, given, extra))); _solve_stoppable(a, used, options, signal))
        sol = try
            solve_with(extra)
        catch e
            # the edits violate the algebraic equations of a DAE
            alg = haskey(merge(plan.options, given), :initializealg) ? nothing : _repair_algorithm(prob)
            (e isa SciMLBase.CheckInitFailureError || _is_implicit_dae(prob)) && alg !== nothing || rethrow()
            extra = (; initializealg = alg)
            solve_with(extra)
        end
        if !isempty(extra)
            plan = ResolvePlan(plan.adapter, plan.parent, plan.symbols, plan.edits, merge(plan.options, extra), plan.assumed, [plan.notes; "the algebraic states at the start were solved for again with $(nameof(typeof(extra.initializealg)))"])
        end
        signal.fired === :none || return stopped()
        isempty(sol.u) && return finish(:failed, "the solver returned no states ($(Symbol(sol.retcode)))")
        # an edit against an equation of the model also makes its initialization fail
        no_start = sol.retcode == SciMLBase.ReturnCode.InitialFailure
        why = no_start || SciMLBase.successful_retcode(sol) ? _not_held(plan, prob, sol) : nothing
        why === nothing || return finish(:rejected, why)
        no_start && return finish(:failed, "no start values satisfy the equations of the model with these edits")
        SciMLBase.successful_retcode(sol) || return finish(:failed, _retcode_item(sol.retcode).message; adapter = _resolved_adapter(plan, sol, prob))
        return finish(:done; adapter = _resolved_adapter(plan, sol, prob), notes = [plan.notes; _outcome_notes(plan, sol)])
    catch e
        e isa InterruptException && rethrow()
        return finish(:failed, _solve_error(e))
    end
end

function _solve_error(e)
    e isa SciMLBase.CheckInitFailureError &&
        return "the start values violate the algebraic equations (residual $(_fmt(e.normresid))): load OrdinaryDiffEqNonlinearSolve, or pass `solve_kwargs = (; initializealg = ...)`, to have the algebraic states solved for"
    return short_error(e)
end

_resolved_adapter(plan::ResolvePlan, sol, prob) = SolutionAdapter(
    sol; prob, plan.adapter.invariants,
    resolving = ResolveSettings(plan.adapter.resolving.kwargs, plan.adapter.resolving.solver; origin = (; plan.adapter, edits = _edited_values(plan)))
)

_edited_values(plan::ResolvePlan) = Pair{SymbolDescriptor, Real}[_edited_symbol(e, plan.adapter, plan.symbols) => _new_value(e) for e in plan.edits]
_new_value(e::ParameterEdit) = e.new
_new_value(e::StateEdit) = only(e.new)
_edited_symbol(e::ParameterEdit, a, symbols) = e.desc
function _edited_symbol(e::StateEdit, a, symbols)
    prob = _inner_problem(a.prob)
    return symbols[findfirst(d -> d.kind === :state && _state_index(prob, d) == only(e.indices), symbols)]
end

# The problem with the edits applied. Named quantities are given to `remake` by name, so that a
# ModelingToolkit model also updates what depends on them.
function _edited_problem(prob, plan::ResolvePlan)
    inner = _inner_problem(prob)
    ps = ParameterEdit[e for e in plan.edits if e isa ParameterEdit]
    us = [_edited_symbol(e, plan.adapter, plan.symbols) => _new_value(e) for e in plan.edits if e isa StateEdit]
    kws = (;)
    if !isempty(ps)
        p = all(e -> e.desc.key.mode === :sii, ps) ? [e.desc.key.ref => e.new for e in ps] :
            foldl((p, e) -> _with_entry(p, e.desc.key, e.new), ps; init = inner.p)
        kws = merge(kws, (; p))
    end
    if !isempty(us)
        u0 = all(((d, _),) -> !(d.key isa Integer), us) ? [d.key => v for (d, v) in us] :
            foldl((u, (d, v)) -> _with_item(u, d.key, v), us; init = _model_state(inner.u0))
        kws = merge(kws, (; u0))
    end
    return SciMLBase.remake(prob; kws...)
end

# Behind the states of a problem with variable-rate jumps come its integrated rates.
_model_state(u) = hasproperty(u, :jump_u) ? u.u : u

_with_entry(p, key::ParamKey, v) = key.mode === :index && p isa AbstractVector ? _with_item(p, key.ref, v) : set_param(p, key, v)
_with_item(::Number, _, v) = v
_with_item(u::AbstractArray, k, v) = _with_component(eltype(u) <: Integer && !(v isa Integer) && !isinteger(v) ? Float64.(u) : u, k, v)

# Why an edited value is not what the run started with, or `nothing`.
function _not_held(plan::ResolvePlan, prob, sol)
    held(x, v) = isapprox(x, v; rtol = 1.0e-6, atol = 1.0e-9)
    idxs = get(plan.options, :save_idxs, nothing)
    started = sol.t[1] == _inner_problem(prob).tspan[1] && (idxs === nothing || idxs isa Integer || idxs isa AbstractVector{<:Integer})
    for e in plan.edits
        d, v = _edited_symbol(e, plan.adapter, plan.symbols), _new_value(e)
        k = e isa StateEdit ? only(e.indices) : 0
        j = e isa ParameterEdit || idxs === nothing ? k : findfirst(==(k), _flat(idxs))
        got = e isa ParameterEdit ? _value_in(prob, d) : started && j !== nothing ? _flat(sol.u[1])[j] : v
        held(got, v) || return "$(d.label) = $(_fmt(v)) did not hold: the model sets it to $(_fmt(got)), because an equation or another parameter determines it"
    end
    return nothing
end

function _outcome_notes(plan::ResolvePlan, sol)
    notes, old, prob = String[], plan.adapter.sol, _inner_problem(plan.adapter.prob)
    (sol.retcode == SciMLBase.ReturnCode.Terminated || (_is_dde(prob) && sol.t[end] < prob.tspan[2])) && push!(notes, "a callback of the model ended the run at t = $(_fmt(sol.t[end]))")
    u, v = _flat(old.u[1]), _flat(sol.u[1])
    (old.t[1] == sol.t[1] == prob.tspan[1] && length(u) == length(v) == length(_flat(prob.u0))) || return notes
    edited = Set(only(e.indices) for e in plan.edits if e isa StateEdit)
    moved = String[]
    for d in plan.symbols
        d.kind === :state || continue
        k = _state_index(prob, d)
        k in edited || isapprox(u[k], v[k]; rtol = 1.0e-6, atol = 1.0e-9) || push!(moved, "$(d.label) $(_fmt(u[k])) → $(_fmt(v[k]))")
    end
    isempty(moved) || push!(notes, "start values set by the model: " * join(first(moved, 3), ", ") * (length(moved) > 3 ? ", …" : ""))
    return notes
end
