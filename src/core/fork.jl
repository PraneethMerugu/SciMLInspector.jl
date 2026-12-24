# Fork rules: how a run of each problem type is continued from one of its own points with
# edited parameters or states. `plan_fork` decides and describes, `execute_fork` runs.

# ---- delay problems: an integrator restarted mid-run needs the past it came from ----------

"""
    ForkHistory(h0, sol, t0)

History function of a delay problem restarted mid-run (fork or rewind): the parent's
dense solution `sol` for `t ≥ t0`, and the parent's own history `h0` before `t0`. Nested
forks chain, because a fork's `h0` is itself a `ForkHistory`. At the start of a run there is only `h0` (`t0 = Inf`).
"""
struct ForkHistory{H, S}
    h0::H
    sol::S
    t0::Float64
end
(fh::ForkHistory)(p, t; idxs = nothing) = t < fh.t0 ? _call_history(fh.h0, p, t, idxs) : fh.sol(t; idxs)
(fh::ForkHistory)(out, p, t; idxs = nothing) = t < fh.t0 ? _call_history!(fh.h0, out, p, t, idxs) : fh.sol(out, t; idxs)
_call_history(h, p, t, ::Nothing) = h(p, t)
_call_history(h, p, t, idxs) = h(p, t; idxs)
_call_history!(h, out, p, t, ::Nothing) = h(out, p, t)
_call_history!(h, out, p, t, idxs) = h(out, p, t; idxs)

_is_dde(prob) = prob isa SciMLBase.AbstractDDEProblem

_has_dense_past(src) = hasproperty(src.sol, :dense) && src.sol.dense
_at_start(src) = src.t == first(src.sol.prob.tspan)
const NO_DENSE_PAST = "a delay problem needs its dense history to fork or rewind, but this integrator does not save every step: create it with `save_everystep = true` (inspect(prob, alg) does this)"

# Freeze the parent's past up to `t` (a deep copy, so later rewinds or restarts of the
# source cannot change it).
function _fork_history(src, t::Real)
    sol = src.sol
    _at_start(src) && return ForkHistory(sol.prob.h, nothing, Inf)      # nothing recorded yet
    _has_dense_past(src) || throw(ArgumentError(NO_DENSE_PAST))
    last(sol.t) >= t || throw(ArgumentError("the recorded history ends at t = $(_fmt(last(sol.t))), before the checkpoint at t = $(_fmt(t)): take a new checkpoint"))
    return ForkHistory(sol.prob.h, deepcopy(sol), Float64(first(sol.t)))
end

# ---- edits of a live run ------------------------------------------------------------------

"""
    _edit_plan(adapter, u, p) -> Union{Nothing, NamedTuple, String}

How a live run takes on the state `u` and the parameters `p`: `nothing` in place, a `NamedTuple` with a new integrator that has these
further options, or the reason why it cannot.
"""
function _edit_plan(a, u, p)
    integ, prob = a.integ, a.prob === nothing ? nothing : _inner_problem(a.prob)
    known = prob !== nothing && a.alg !== nothing
    if _is_implicit_dae(prob)
        _repairs_algebraic(integ) && return nothing
        alg = _repair_algorithm(a)
        return alg === nothing ? _NO_REPAIR : (; initializealg = alg)
    end
    options = _consistent_start(a, u, p, integ.t)
    options isa String && return options
    # after a change the solver initializes a DAE again, a ModelingToolkit model from its initial values
    model = !isempty(_algebraic_rows(integ)) && !_repairs_algebraic(integ) && SciMLBase.has_initialization_data(integ.sol.prob.f)
    model && !known && return "this integrator would go back to its initial values: use inspect(prob, alg)"
    return known && (model || !isempty(options)) ? options : nothing
end

# Options with which a DAE starts from `(u, p, t)`, or the reason why it cannot.
function _consistent_start(a, u, p, t)
    err = _dae_edit_error(a.integ, u, p, t)
    err === nothing && return (;)
    alg = _repair_algorithm(a)
    return alg === nothing ? err : (; initializealg = alg)
end

# ---- fork points and plans ---------------------------------------------------------------

"""
    ForkPoint(parent, t, u, p, past, provenance; event = nothing, memory = [], stops = Float64[], storage = RunStorage(), du = nothing)

Self-contained snapshot of a run from which it can be continued: item id, time, state,
parameters, the past a delay problem needs (a `ForkHistory`, or `nothing`), the
run's provenance up to here, the event its last step ended on, the data and the schedules its callbacks keep, its later stops, and
the derivatives of a fully implicit problem. Nothing in it changes when the parent run goes on, rewinds, or
restarts.
"""
struct ForkPoint
    parent::Symbol
    t::Float64
    u::Any
    p::Any
    past::Any
    provenance::Provenance
    event::Union{Nothing, EventMark}
    memory::Vector{Vector{Any}}
    stops::Vector{Float64}
    storage::RunStorage
    du::Any
end
ForkPoint(parent, t, u, p, past, provenance; event = nothing, memory = Vector{Any}[], stops = Float64[], storage = RunStorage(), du = nothing) =
    ForkPoint(parent, t, u, p, past, provenance, event, memory, stops, storage, du)
# The same point with another state and other parameters.
_with_values(pt::ForkPoint, u, p) = ForkPoint(pt.parent, pt.t, u, p, pt.past, pt.provenance, pt.event, pt.memory, pt.stops, pt.storage, pt.du)

# The time span from `t` on, in the type of the problem's own.
function _span_from(prob, t::Real, tf::Real)
    T = eltype(_inner_problem(prob).tspan)
    of(x) = T <: Integer && !isinteger(x) ? x : convert(T, x)
    return isconcretetype(T) && isfinite(tf) ? (of(t), of(tf)) : (t, tf)
end

"""
    fork_point(adapter; id = :A, provenance = Provenance(NotebookSource())) -> ForkPoint

Snapshot of the run's current state.
"""
function fork_point(a::IntegratorAdapter; id::Symbol = :A, provenance::Provenance = Provenance(NotebookSource()))
    integ = a.integ
    t = Float64(integ.t)
    past = _is_dde(a.prob) && (_at_start(integ) || _has_dense_past(integ)) ? _fork_history(integ, t) : nothing
    return ForkPoint(id, t, _copy_state(integ.u), deepcopy(integ.p), past, copy(provenance), _event_mark(integ), _callback_memory(integ), _later_stops(integ), deepcopy(a.storage), _is_implicit_dae(a.prob) ? copy(solver_call(SciMLBase.get_du, integ)) : nothing)
end
function fork_point(a::SummaryRunAdapter; id::Symbol = :A, provenance::Provenance = Provenance(NotebookSource()))
    prob = _nonlinear_problem(a)
    prob === nothing && throw(ArgumentError("these metrics carry no problem to solve again"))
    return ForkPoint(id, 0.0, _copy_state(prob.u0), deepcopy(prob.p), nothing, copy(provenance))
end

"""
    ForkPlan(parent, t, u, du, p, seed, edits, notes, faithfulness, extra)

What [`execute_fork`](@ref) will do: continue item `parent` from time `t` with state `u` and
parameters `p`, both with `edits` already applied (a vector of `ParameterEdit` and
`StateEdit`). `seed` is the noise seed of stochastic runs, `du` is free for rules that
need state derivatives, `notes` are shown in the fork dialog, and `extra` holds rule-specific
data.
"""
struct ForkPlan
    parent::Symbol
    t::Float64
    u::Any
    du::Any
    p::Any
    seed::Union{Nothing, UInt64}
    edits::Vector{AbstractProvenanceEvent}
    notes::Vector{String}
    faithfulness::Faithfulness
    extra::NamedTuple
end

# ---- rules -------------------------------------------------------------------------------

"""
    AbstractForkRule

How runs of one kind are forked. Methods: [`can_fork`](@ref), [`plan_fork`](@ref),
[`execute_fork`](@ref). The defaults restart with `remake` and `init`, as for ordinary problems. A domain
package returns its own rule from [`fork_rule`](@ref)`(::ItsAdapter)`, or for live runs from
[`fork_rule_for_problem`](@ref)`(::ItsProblem)`.
"""
abstract type AbstractForkRule end

"""Ordinary and discrete problems: state and parameters are all a restart needs."""
struct ODEForkRule <: AbstractForkRule end

"""Delay problems: the fork's history is the parent's own trajectory."""
struct DDEForkRule <: AbstractForkRule end

"""
    DAEForkRule(initializealg = nothing)

Mass-matrix DAEs: the start state must satisfy the algebraic equations. With an
`initializealg` that repairs them (such as `BrownFullBasicInit()`), edits re-solve the algebraic
states; with `nothing` the integrator's own setting holds, and a run that only checks them
rejects inconsistent edits.
"""
struct DAEForkRule <: AbstractForkRule
    initializealg::Any
end
DAEForkRule() = DAEForkRule(nothing)

"""
Stochastic differential equations. Every fork gets its own seed: keeping the problem's seed
would replay the noise the parent saw from its start.
"""
struct SDEForkRule <: AbstractForkRule end

"""
Jump problems. As `SDEForkRule`, on an isolated copy, because `remake` shares the
problem's mutable jump state.
"""
struct JumpForkRule <: AbstractForkRule end

"""Nonlinear problems: a fork is a new solve with edited parameters or initial guess."""
struct ResolveRule <: AbstractForkRule end

"""
    NotForkable(reason)
"""
struct NotForkable <: AbstractForkRule
    reason::String
end

"""
    fork_rule(adapter) -> AbstractForkRule
    fork_rule(item) -> AbstractForkRule

The rule of a run. Domain packages dispatch on their adapter; the built-in adapters fall back
to [`fork_rule_for_problem`](@ref).
"""
fork_rule(it::AbstractItem) = fork_rule(run_adapter(it))
fork_rule(::AbstractRunAdapter) = NotForkable("only live runs can be forked: use inspect(prob, alg)")
function fork_rule(a::IntegratorAdapter)
    (a.prob === nothing || a.alg === nothing) &&
        return NotForkable("a fork needs the problem and the algorithm: use inspect(prob, alg)")
    rule = fork_rule_for_problem(a.prob)
    given = get(a.init_kwargs, :initializealg, nothing)
    rule isa ODEForkRule && !isempty(_algebraic_rows(a.integ)) && return DAEForkRule(given === nothing ? _repair_algorithm(a.prob) : given)
    if rule isa DAEForkRule
        given === nothing && _repair_algorithm(a.prob) === nothing && return NotForkable(_NO_REPAIR)
        return DAEForkRule(given === nothing ? _repair_algorithm(a.prob) : given)
    end
    return rule
end
fork_rule(a::SummaryRunAdapter) = _nonlinear_problem(a) === nothing ? NotForkable("these metrics carry no problem to solve again") : ResolveRule()

_nonlinear_problem(a::SummaryRunAdapter) = a.source isa SciMLBase.AbstractNonlinearSolution ? a.source.prob : nothing

"""
    fork_rule_for_problem(prob) -> AbstractForkRule

Built-in rule for a SciML problem type.
"""
fork_rule_for_problem(prob) = NotForkable("no fork rule for $(nameof(typeof(prob))): define `fork_rule` for its adapter")
fork_rule_for_problem(::Union{SciMLBase.AbstractODEProblem, SciMLBase.AbstractDiscreteProblem}) = ODEForkRule()
fork_rule_for_problem(::SciMLBase.AbstractDDEProblem) = DDEForkRule()
fork_rule_for_problem(::SciMLBase.AbstractRODEProblem) = SDEForkRule()
fork_rule_for_problem(::SciMLBase.AbstractJumpProblem) = JumpForkRule()
fork_rule_for_problem(::SciMLBase.AbstractNonlinearProblem) = ResolveRule()
fork_rule_for_problem(::SciMLBase.AbstractSDDEProblem) = NotForkable("stochastic delay problems are not supported: a fork would need both the past and the noise of its parent")
fork_rule_for_problem(::SciMLBase.AbstractDAEProblem) = DAEForkRule(nothing)

"""
    can_fork(rule, adapter, point) -> Availability

Whether the run can be forked from `point`, with the reason when it cannot.
"""
can_fork(::AbstractForkRule, a::AbstractRunAdapter, pt::ForkPoint) = _time_left(a, pt)
can_fork(r::NotForkable, ::AbstractRunAdapter, ::ForkPoint) = unavailable(r.reason)
can_fork(::ResolveRule, ::AbstractRunAdapter, ::ForkPoint) = available()
function can_fork(::DDEForkRule, a::AbstractRunAdapter, pt::ForkPoint)
    pt.past === nothing && return unavailable(NO_DENSE_PAST)
    return _time_left(a, pt)
end
function _time_left(a::AbstractRunAdapter, pt::ForkPoint)
    _is_before(a.integ, pt.t, tspan_end(a.integ)) && return available()
    return unavailable("this state is at the end of the time span, so a fork would be empty: fork from an earlier checkpoint")
end

"""
    plan_fork(rule, adapter, point; edits = (), seed = nothing) -> ForkPlan

Check a fork and describe it without running it. `edits` are `name => value` pairs (or a
`NamedTuple`) of tunable parameters and scalar states. Stochastic rules draw a fresh seed when
`seed` is `nothing`. Throws an `ArgumentError` with a readable reason when the fork is
impossible or an edit is invalid.
"""
function plan_fork(rule::AbstractForkRule, a::AbstractRunAdapter, pt::ForkPoint; edits = (), seed::Union{Nothing, Integer} = nothing)
    av = can_fork(rule, a, pt)
    av.ok || throw(ArgumentError(av.reason))
    u, p, evs = _apply_edits(a, pt, edits)
    d = _plan_details(rule, a, pt, u, p, evs, seed)
    f = combine(provenance_faithfulness(Provenance(ForkSource(pt.parent, pt.t, pt.provenance, evs))), _options_of(rule, a), d.faithfulness)
    return ForkPlan(pt.parent, pt.t, u, pt.du, p, d.seed, evs, d.notes, f, d.extra)
end

_details(; seed = nothing, notes = String[], faithfulness = Faithfulness(Exact), extra = (;)) = (; seed, notes, faithfulness, extra)
_plan_details(::AbstractForkRule, a, pt, u, p, evs, seed) = _details()
_plan_details(::ResolveRule, a, pt, u, p, evs, seed) =
    _details(; faithfulness = Faithfulness(Unverified; caveats = [UNSTORED_OPTIONS]))

function _plan_details(::DDEForkRule, a, pt, u, p, evs, seed)
    notes = [isfinite(pt.past.t0) ? "history from $(pt.parent) on [$(_fmt(pt.past.t0)), $(_fmt(pt.t))]" : "the history $(pt.parent) started with"]
    lags = hasproperty(a.prob, :constant_lags) ? a.prob.constant_lags : nothing
    if lags !== nothing && !isempty(lags) && any(e -> e isa ParameterEdit, evs)
        push!(notes, "constant_lags stay $(join(_fmt.(lags), ", ")): if an edited parameter is a delay, its discontinuities are found by error control only")
    end
    return _details(; notes, extra = (; h = pt.past))
end

function _plan_details(r::DAEForkRule, a, pt, u, p, evs, seed)
    integ = a.integ
    # forks drop a problem's own initialization data, so its default initialisation only checks
    repairs = _repairs(_init_algorithm(r, integ))
    if !isempty(evs)
        err = _dae_edit_error(integ, u, p, pt.t; repairs)
        err === nothing || throw(ArgumentError("fork rejected: $err"))
    end
    note = repairs && _is_implicit_dae(a.prob) ? "derivatives and algebraic states re-solved with $(_init_name(r, integ))" : repairs ? "algebraic states re-solved with $(_init_name(r, integ))" : "algebraic equations are checked, not re-solved"
    return _details(; notes = [note])
end
_init_algorithm(r::DAEForkRule, integ) = r.initializealg === nothing ? integ.initializealg : r.initializealg
_init_name(r::DAEForkRule, integ) = string(nameof(typeof(_init_algorithm(r, integ))))

function _plan_details(::Union{SDEForkRule, JumpForkRule}, a, pt, u, p, evs, seed)
    s = seed === nothing ? rand(UInt64(1):typemax(UInt64)) : UInt64(seed)
    iszero(s) && throw(ArgumentError("seed 0 means \"no seed\": pass a positive seed"))
    return _details(; seed = s, notes = ["new noise from t = $(_fmt(pt.t))"], faithfulness = _UNVERIFIED_NOISE)
end

"""
    execute_fork(rule, adapter, plan) -> integrator or solution

Run a [`ForkPlan`](@ref): a new integrator for time-dependent problems, a solution for
`ResolveRule`.
"""
function execute_fork(rule::AbstractForkRule, a::AbstractRunAdapter, plan::ForkPlan)
    tf = tspan_end(a.integ)
    own, kwargs = _own_inputs(a)
    prob = SciMLBase.remake(
        own; u0 = _copy_state(plan.u), tspan = _span_from(a.prob, plan.t, tf), p = _own_parameters(a, own, plan.p),
        _without_initialization(own)..., _fork_problem_kwargs(rule, plan)...
    )
    return solver_call(CommonSolve.init, _isolate(rule, prob), a.alg; merge(kwargs, fork_options(rule), _seed_kwarg(plan))...)
end
# Problem and keywords for one more run. Callbacks that keep data get their own copy, together with the model, which
# may read the same data.
_own_inputs(a::IntegratorAdapter) = _has_memory(a.integ) ? deepcopy((a.prob, a.init_kwargs)) : (a.prob, a.init_kwargs)
_own_inputs(a::AbstractRunAdapter) = (a.prob, a.init_kwargs)
# Parameters for that run. A callback can hold the same object as the problem, which then stays the one in use.
_own_parameters(a::AbstractRunAdapter, own, p) = deepcopy(p)
_own_parameters(a::IntegratorAdapter, own, p) = own === a.prob || own isa SciMLBase.AbstractJumpProblem ? deepcopy(p) : _merged(own.p, p, Base.IdDict{Any, Any}())
_holds_parameters(integ) = ismutabletype(typeof(integ.p)) && any(c -> any(x -> x === integ.p, _mutable_data(c)), _own_callbacks(integ))
execute_fork(r::NotForkable, ::AbstractRunAdapter, ::ForkPlan) = throw(ArgumentError(r.reason))
function execute_fork(::ResolveRule, a::SummaryRunAdapter, plan::ForkPlan)
    prob = SciMLBase.remake(_nonlinear_problem(a); u0 = _copy_state(plan.u), p = deepcopy(plan.p))
    alg = a.source.alg
    return alg === nothing ? solver_call(CommonSolve.solve, prob) : solver_call(CommonSolve.solve, prob, alg)
end

# ModelingToolkit problems carry initialization data that solves `u0` again from the model's own
# initial values, which would silently move a fork back to them. The plan's state is complete.
_without_initialization(prob) =
    hasproperty(prob, :f) && SciMLBase.has_initialization_data(prob.f) ? (; build_initializeprob = false) : (;)

_fork_problem_kwargs(::AbstractForkRule, ::ForkPlan) = (;)
_fork_problem_kwargs(::DDEForkRule, plan::ForkPlan) = (; h = plan.extra.h)
_fork_problem_kwargs(::DAEForkRule, plan::ForkPlan) = plan.du === nothing ? (;) : (; du0 = copy(plan.du))
_seed_kwarg(plan::ForkPlan) = plan.seed === nothing ? (;) : (; plan.seed)

"""
    fork_options(rule) -> NamedTuple

Solver keywords the rule adds to the run's own; the forked run keeps them.
"""
fork_options(::AbstractForkRule) = (;)
fork_options(r::DAEForkRule) = r.initializealg === nothing ? (;) : (; r.initializealg)
_options_of(::ResolveRule, a) = Faithfulness(Exact)
_options_of(rule, a) = options_faithfulness(a, merge(_run_options(a), fork_options(rule)))
_isolate(::AbstractForkRule, prob) = prob
_isolate(::JumpForkRule, prob) = deepcopy(prob)

"""
    reinit_event(rule, adapter, plan, integ) -> Union{Nothing, Reinitialized}

What the start of a fork changed beyond its plan: the re-solved algebraic states of a DAE.
"""
reinit_event(::AbstractForkRule, ::AbstractRunAdapter, ::ForkPlan, integ) = nothing
function reinit_event(r::DAEForkRule, a::AbstractRunAdapter, plan::ForkPlan, integ)
    change = _largest(integ.u .- plan.u)
    # what the solver tolerates anyway is not a change
    change <= 10 * _scalar_abstol(integ) && return nothing
    return Reinitialized(plan.t, "algebraic states re-solved with $(_init_name(r, a.integ))", change)
end

"""
    preview_fork(rule, adapter, plan) -> Vector{String}

Lines for the fork dialog. The default is `plan.notes`; an edited DAE whose algebraic states are
re-solved is started once to show how far they move.
"""
preview_fork(::AbstractForkRule, ::AbstractRunAdapter, plan::ForkPlan) = plan.notes
function preview_fork(r::DAEForkRule, a::AbstractRunAdapter, plan::ForkPlan)
    isempty(plan.edits) && return plan.notes
    ev = reinit_event(r, a, plan, execute_fork(r, a, plan))
    return ev === nothing ? plan.notes : [event_label(ev)]
end

# ---- edits -------------------------------------------------------------------------------

_edit_catalog(a::AbstractRunAdapter) = inspectable_symbols(a)
function _edit_catalog(a::SummaryRunAdapter)
    prob = _nonlinear_problem(a)
    return sciml_catalog(prob, prob.u0, prob.p)
end
_edit_target(a::AbstractRunAdapter) = index_provider(a)
_edit_target(a::SummaryRunAdapter) = _nonlinear_problem(a)

# Edited copies of the point's state and parameters, and the edits as events. Edits that change
# nothing are left out.
function _apply_edits(a::AbstractRunAdapter, pt::ForkPoint, edits)
    u, p = _copy_state(pt.u), deepcopy(pt.p)
    evs = AbstractProvenanceEvent[]
    target = _edit_target(a)
    cat = _edit_catalog(a)
    for (name, val) in (edits isa NamedTuple ? pairs(edits) : edits)
        nm = Symbol(name)
        val isa Real && isfinite(val) || throw(ArgumentError("$nm: the new value must be a finite number"))
        i = findfirst(d -> d.name === nm && d.kind in (:parameter, :state), cat)
        i === nothing && throw(ArgumentError("unknown parameter or state `$nm`"))
        d = cat[i]
        if d.kind === :parameter
            d.tunable || throw(ArgumentError("$(d.name) is not tunable"))
            old = param_value(target, p, d.key)
            old == val && continue
            p = _with_param(target, p, d.key, val)
            push!(evs, ParameterEdit(pt.t, d, old, param_value(target, p, d.key)))
        else
            k = d.key isa Integer ? Int(d.key) : Int(SII.variable_index(target, d.key))
            old = Float64(u[k])
            old == val && continue
            u = _with_component(u, k, val)
            push!(evs, StateEdit(pt.t, [k], [old], [Float64(val)], "$(d.label) $(_fmt(old)) → $(_fmt(val))"))
        end
    end
    return u, p, evs
end

# Set one state component, in place where the state allows it.
_with_component(u::Number, ::Integer, val) = convert(typeof(u), val)
function _with_component(u::AbstractArray, k::Integer, val)
    ismutable(u) && return (u[k] = val; u)
    _has_items(u) || return Base.setindex(u, val, k)
    v = copy(u)
    v[k] = val
    return v
end
# An immutable array around mutable ones, like the `ArrayPartition` of a second-order problem.
_has_items(u::AbstractArray) = !hasmethod(Base.setindex, Tuple{typeof(u), eltype(u), Int})

# A new parameter object with one entry changed; `p` itself is left alone.
function _with_param(target, p, key::ParamKey, val)
    key.mode === :sii || return set_param(deepcopy(p), key, val)
    old = param_value(target, p, key)
    return SII.setp_oop(target, key.ref)(SII.ProblemState(; p), convert(typeof(old), val))
end
