# Live steering of a DEIntegrator: step/play/pause with browser backpressure, tunable
# parameters, symbolic watchpoints, checkpoints, rewind, and forks.
#
# Concurrency model: every integrator mutation happens while holding `ctrl.lock` (stepping,
# parameter changes, perturbations, rewind, fork). UI callbacks may arrive on any task;
# the play loop is a single task. Only plain `Int`s cross the WebSocket (invariant 5).

"""
    LiveController(state::SessionState; stride = 1)

Steers the active item of a live session, a `LiveBranchItem`. Public operations:
`CommonSolve.step!(ctrl[, n])`, [`play!`](@ref), [`pause!`](@ref),
[`set_parameter!`](@ref), [`set_watch!`](@ref), [`checkpoint!`](@ref), [`rewind!`](@ref),
[`fork!`](@ref), [`steer!`](@ref). Every intervention is logged in the item's provenance. The UI status is `ctrl.status[]`, one of
`:paused`, `:running`, `:breakpoint`, `:finished`, `:error`.
"""
mutable struct LiveController
    state::SessionState
    running::Observable{Bool}
    status::Observable{Symbol}
    stride::Observable{Int}
    render_tick::Observable{Int}
    ack_tick::Observable{Int}
    acked::Threads.Atomic{Int}
    clients::Threads.Atomic{Int}
    lock::ReentrantLock
    wake::Base.Event
    watch::Union{Nothing, CompiledExpr}
    watch_prev::Bool
    watch_status::Observable{String}
    watch_error::Observable{String}
    last_error::Observable{String}
    message::Observable{String}
    task::Union{Nothing, Task}
    closed::Threads.Atomic{Bool}
    frame_interval::Float64
    ack_timeout::Float64
    # bumped whenever the active item's parameters may have changed (edit, rewind, fork, other
    # item steered), so widgets and host controls re-read them
    param_version::Observable{Int}
end

function LiveController(st::SessionState; stride::Integer = 1, frame_interval::Real = 1 / 60, ack_timeout::Real = 0.5)
    a = st.adapter
    a isa IntegratorAdapter || throw(ArgumentError("LiveController requires an IntegratorAdapter"))
    ctrl = LiveController(
        st, Observable(false), Observable(:paused), Observable(max(1, Int(stride))),
        Observable(0), Observable(0), Threads.Atomic{Int}(0), Threads.Atomic{Int}(0),
        ReentrantLock(), Base.Event(true), nothing, false,
        Observable(""), Observable(""), Observable(""), Observable(""),
        nothing, Threads.Atomic{Bool}(false),
        Float64(frame_interval), Float64(ack_timeout), Observable(0),
    )
    track!(st, on(seq -> (Threads.atomic_max!(ctrl.acked, seq); nothing), ctrl.ack_tick))
    st.on_click = (ps, click) -> run_tool!(ctrl, ps.canvas, ps.tool[], click)
    integrator_finished(a.integ) && (ctrl.status[] = :finished)
    return ctrl
end

status_label(s::Symbol) =
    s === :running ? "● RUNNING" : s === :paused ? "⏸ PAUSED" : s === :breakpoint ? "⛔ BREAKPOINT" :
    s === :finished ? "⏹ FINISHED" : "⚠ ERROR"

steered_item(ctrl::LiveController) = active_item(ctrl.state)::LiveBranchItem
live_adapter(ctrl::LiveController) = steered_item(ctrl).adapter
active_integ(ctrl::LiveController) = live_adapter(ctrl).integ

# Tell the plots that the run changed. The clock moves along while it follows the run; with
# `follow = true` it starts to, for actions that change which state the user is looking at.
function _publish!(ctrl::LiveController; follow::Bool = is_following(ctrl.state))
    st = ctrl.state
    follow && _set_cursor_quietly!(st, _newest_cursor(st.adapter))
    st.data_version[] += 1
    ctrl.render_tick[] += 1
    return nothing
end

# `set_u!` refuses integrators that save every step; mutable states are edited in place and
# flagged as a derivative discontinuity instead (what `set_u!` does after its checks).
function _set_state!(integ, u)
    integ.u isa AbstractArray && ismutable(integ.u) ? copyto!(integ.u, u) : SciMLBase.set_u!(integ, u)
    return _edited!(integ)
end

# Record something done to the item: log entry, "since mark" counters, item list.
function _log_intervention!(ctrl::LiveController, it::LiveBranchItem, events::AbstractProvenanceEvent...)
    foreach(e -> log_event!(it.provenance, e), events)
    _log_restart!(it)
    it.adapter.stats_baseline = _copy_stats(_integ_stats(it.adapter.integ))
    ctrl.state.items_version[] += 1
    return nothing
end

# An edit made a new integrator: a script needs the same options from the start on.
function _log_restart!(it::LiveBranchItem)
    r = it.adapter.restarted
    r === nothing && return nothing
    it.adapter.restarted = nothing
    it.doubts = union(it.doubts, r.doubts)
    prov, s = it.provenance, it.provenance.start
    it.provenance = Provenance(prov.source, RunStart(s.t, s.u, s.p, s.seed, merge(s.options, r.options), s.event, s.stops), prov.events)
    isempty(r.options) || log_event!(it.provenance, Reinitialized(it.adapter.integ.t, "algebraic states re-solved with $(nameof(typeof(r.options.initializealg)))"))
    return nothing
end

# Nothing was done, and why: shown as a problem, in place of what was done last.
function _refuse!(ctrl::LiveController, why::AbstractString)
    ctrl.message[] = ""
    ctrl.last_error[] = why
    return nothing
end

# The event a parameter or state edit causes in a DAE that re-solves its algebraic states at
# the next step, or nothing.
function _repair_events(integ)
    (isempty(_algebraic_rows(integ)) || !_repairs_algebraic(integ)) && return ()
    return (Reinitialized(integ.t, "algebraic states re-solved with $(nameof(typeof(integ.initializealg)))"),)
end

# Stochastic runs restarted by `reinit!` continue with other noise than an unbroken run.
_noise_events(a::IntegratorAdapter, what::AbstractString) =
    _is_random(a.prob) ? (Reinitialized(a.integ.t, what; exact = false),) : ()

_reset_watch!(ctrl::LiveController) = (
    a = live_adapter(ctrl);
    ctrl.watch_prev = ctrl.watch === nothing ? false : expr_truthy(evaluate_expr(a, ctrl.watch, frame_count(a)));
    nothing
)

function _watch_hit!(ctrl::LiveController)
    w = ctrl.watch
    w === nothing && return false
    a = live_adapter(ctrl)
    v = try
        evaluate_expr(a, w, frame_count(a))
    catch e
        e isa InterruptException && rethrow()
        ctrl.watch_error[] = short_error(e)
        ctrl.watch = nothing
        return false
    end
    now_true = expr_truthy(v)
    hit = now_true && !ctrl.watch_prev
    ctrl.watch_prev = now_true
    if hit
        t = active_integ(ctrl).t
        ctrl.watch_status[] = "Breakpoint @ $(time_label(a))=$(_fmt(t)): $(w.source)"
    end
    return hit
end

"""
    CommonSolve.step!(ctrl::LiveController, n = ctrl.stride[]) -> ctrl

Advance the active item by `n` internal integrator steps, recording every step. Stops early
(deterministically, at the first step where it becomes true) when the watch expression fires,
when the solver finds the same event again, or when the integrator finishes.
"""
function CommonSolve.step!(ctrl::LiveController, n::Integer = ctrl.stride[])
    ctrl.closed[] && return ctrl
    n >= 1 || throw(ArgumentError("stride must be a positive integer, got $n"))
    lock(ctrl.lock) do
        it = steered_item(ctrl)
        a = it.adapter
        integ = a.integ
        if integrator_finished(integ)
            ctrl.running[] = false
            ctrl.status[] = :finished
            ctrl.message[] = _finished_note(it)
            return nothing
        end
        ctrl.status[] in (:breakpoint, :error) && (ctrl.status[] = ctrl.running[] ? :running : :paused)
        p_before, hit, again = a.p_snapshot, false, false
        try
            for _ in 1:n
                again = _advance!(a)
                record!(a)
                a.trimmed === nothing || log_event!(it.provenance, HistoryTrimmed(a.trimmed))
                if (hit = _watch_hit!(ctrl))
                    ctrl.running[] = false
                    ctrl.status[] = :breakpoint
                    break
                end
                if integrator_finished(integ)
                    ctrl.running[] = false
                    failed = integrator_failed(integ)
                    ctrl.status[] = failed ? :error : :finished
                    failed && (ctrl.last_error[] = "Integration stopped: retcode $(Symbol(integ_retcode(integ)))")
                    break
                end
                again && break
            end
            ctrl.last_error[] == "" || ctrl.status[] === :error || (ctrl.last_error[] = "")
            if again && ctrl.status[] !== :error
                pause!(ctrl)
                ctrl.last_error[] = uppercasefirst(_repeated_event(a.repeated[end]))
            end
        catch e
            e isa InterruptException && rethrow()
            ctrl.running[] = false
            ctrl.status[] = :error
            ctrl.last_error[] = short_error(e)
        end
        # a breakpoint is shown, wherever the clock was
        _publish!(ctrl; follow = hit || is_following(ctrl.state))
        a.p_snapshot === p_before || (ctrl.param_version[] += 1)   # a callback changed parameters: widgets follow
        return nothing
    end
    return ctrl
end

_finished_note(it::LiveBranchItem) =
    "$(it.label) has finished at $(time_label(it.adapter)) = $(_fmt(it.adapter.integ.t)). Restart runs it again from $(_fmt(it.origin.t)) with the current parameters; Rewind goes back to the checkpoint."

"""
    play!(ctrl) / pause!(ctrl) / toggle_play!(ctrl)

`toggle_play!` starts a finished run again ([`restart!`](@ref)) and plays it.
"""
function play!(ctrl::LiveController)
    ctrl.closed[] && return ctrl
    if integrator_finished(active_integ(ctrl))
        ctrl.status[] = :finished
        ctrl.message[] = _finished_note(steered_item(ctrl))
        return ctrl
    end
    ctrl.status[] = :running
    ctrl.running[] = true
    notify(ctrl.wake)
    return ctrl
end

"""
    pause!(ctrl) -> ctrl

See [`play!`](@ref).
"""
function pause!(ctrl::LiveController)
    ctrl.running[] = false
    ctrl.status[] === :running && (ctrl.status[] = :paused)
    return ctrl
end

"""
    toggle_play!(ctrl) -> ctrl

See [`play!`](@ref).
"""
function toggle_play!(ctrl::LiveController)
    ctrl.running[] && return pause!(ctrl)
    integrator_finished(active_integ(ctrl)) && restart!(ctrl)
    return play!(ctrl)
end

function start_loop!(ctrl::LiveController)
    ctrl.task === nothing || return ctrl
    # Compile the solver's step and interpolant now, on another thread if there is one: otherwise the first press of
    # Step waits for them.
    T = typeof(active_integ(ctrl))
    Threads.@spawn (precompile(CommonSolve.step!, (T,)); precompile(Tuple{T, Float64}))
    ctrl.task = @async begin
        try
            while !ctrl.closed[]
                if !ctrl.running[]
                    wait(ctrl.wake)
                    continue
                end
                CommonSolve.step!(ctrl, ctrl.stride[])
                tick = ctrl.render_tick[]
                if ctrl.clients[] > 0
                    t0 = time()
                    while ctrl.running[] && !ctrl.closed[] && ctrl.acked[] < tick - 1 && time() - t0 < ctrl.ack_timeout
                        sleep(0.004)
                    end
                end
                sleep(ctrl.frame_interval)
            end
        catch e
            ctrl.closed[] || @warn "SciMLInspector live loop stopped" exception = (e, catch_backtrace())
        end
    end
    return ctrl
end

"""
    set_parameter!(ctrl, name_or_desc, value)

Change a tunable parameter of the active item (SII `setp` for symbolic systems, otherwise
the `p` container), then flag a derivative discontinuity so FSAL caches are refreshed. The edit
is logged, and exports replay it.
"""
function set_parameter!(ctrl::LiveController, d::SymbolDescriptor, val::Real)
    d.kind === :parameter || throw(ArgumentError("$(d.name) is not a parameter"))
    d.tunable || throw(ArgumentError("$(d.name) is not tunable"))
    isfinite(val) || throw(ArgumentError("parameter value must be finite"))
    lock(ctrl.lock) do
        it = steered_item(ctrl)
        a = it.adapter
        integ = a.integ
        k = d.key::ParamKey
        old = current_parameter(ctrl, d)
        checked = !isempty(_algebraic_rows(integ)) || _is_implicit_dae(a.prob)
        p = checked ? _with_param(index_provider(a), integ.p, k, val) : nothing
        plan = checked ? _edit_plan(a, integ.u, p) : nothing
        if plan isa String
            ctrl.param_version[] += 1          # widgets read the value again
            throw(ArgumentError("$(d.label) = $(_fmt(val)) rejected: $plan"))
        elseif plan !== nothing
            _start_anew!(a, integ.u, p, plan)
        elseif k.mode === :sii
            SII.setp(integ, k.ref)(integ, val)
            _edited!(integ)
        else
            newp = set_param(integ.p, k, val)
            newp === integ.p || (integ.p = newp)
            _edited!(integ)
        end
        integ = a.integ
        a.p_snapshot = _snapshot_p(integ.p)
        isempty(a.ps) || (a.ps[end] = a.p_snapshot)
        _log_intervention!(ctrl, it, ParameterEdit(integ.t, d, old, current_parameter(ctrl, d)), _repair_events(integ)...)
        _publish!(ctrl)
        ctrl.param_version[] += 1
    end
    return ctrl
end

function set_parameter!(ctrl::LiveController, name::Union{Symbol, AbstractString}, val::Real)
    nm = Symbol(name)
    i = findfirst(d -> d.kind === :parameter && d.name === nm, inspectable_symbols(live_adapter(ctrl)))
    i === nothing && throw(ArgumentError("unknown parameter `$nm`"))
    return set_parameter!(ctrl, inspectable_symbols(live_adapter(ctrl))[i], val)
end

current_parameter(ctrl::LiveController, d::SymbolDescriptor) =
    param_value(active_integ(ctrl), active_integ(ctrl).p, d.key)

"""
    set_watch!(ctrl, expr_str) -> Union{Nothing, CompiledExpr}

Install a SafeExpr watchpoint, evaluated after every internal step. It fires on a
false → true transition, pausing playback with `"Breakpoint @ t=...: expr"`. An empty string
clears it. Parse or evaluation errors are shown in `ctrl.watch_error` and leave no watch.
"""
function set_watch!(ctrl::LiveController, expr_str::AbstractString)
    txt = strip(String(expr_str))
    ctrl.watch_error[] = ""
    if isempty(txt)
        ctrl.watch = nothing
        ctrl.watch_status[] = ""
        return nothing
    end
    a = live_adapter(ctrl)
    c = try
        compile_symbolic_expr(a, txt)
    catch e
        e isa InterruptException && rethrow()
        ctrl.watch = nothing
        ctrl.watch_status[] = ""
        ctrl.watch_error[] = short_error(e)
        return nothing
    end
    v = try
        lock(() -> evaluate_expr(a, c, frame_count(a)), ctrl.lock)
    catch e
        e isa InterruptException && rethrow()
        ctrl.watch = nothing
        ctrl.watch_status[] = ""
        ctrl.watch_error[] = short_error(e)
        return nothing
    end
    if v isa Real && !(v isa Bool)
        # `x` alone would fire whenever x crosses zero, which is rarely what was meant
        ctrl.watch = nothing
        ctrl.watch_status[] = ""
        ctrl.watch_error[] = "A watch needs a condition that is true or false, such as `$(txt) > 1`; `$(txt)` is a number"
        return nothing
    end
    ctrl.watch = c
    ctrl.watch_prev = expr_truthy(v)
    ctrl.watch_status[] = "Watching: $txt" * (ctrl.watch_prev ? " (currently true; fires on the next false→true transition)" : "")
    return c
end

"""
    checkpoint!(ctrl) -> ForkPoint

Remember the active item's current state for [`rewind!`](@ref) and [`fork!`](@ref). Every item keeps its
own last checkpoint; before the first call that is its start.
"""
function checkpoint!(ctrl::LiveController)
    pt = lock(() -> _current_point(ctrl), ctrl.lock)
    steered_item(ctrl).checkpoint = pt
    ctrl.state.items_version[] += 1
    ctrl.message[] = "Checkpoint saved on $(pt.parent) @ $(time_label(live_adapter(ctrl))) = $(_fmt(pt.t))"
    return pt
end

function _current_point(ctrl::LiveController)
    it = steered_item(ctrl)
    return fork_point(it.adapter; id = it.id, it.provenance)
end

function _restore_p!(integ, p)
    if integ.p isa AbstractArray && p isa AbstractArray
        copyto!(integ.p, p)
    else
        integ.p = deepcopy(p)
    end
    return nothing
end

"""
    rewind!(ctrl) -> ctrl

Restore the last checkpoint of the active item, with its state, parameters and event log, and drop the
history after it. The message says what was dropped.
"""
function rewind!(ctrl::LiveController)
    it = steered_item(ctrl)
    pt = it.checkpoint
    pause!(ctrl)
    lock(ctrl.lock) do
        a = it.adapter
        frames, edits = frame_count(a), count(_is_edit, it.provenance.events)
        it.doubts = union(it.doubts, _restart!(a, pt).doubts)
        a.p_snapshot = _snapshot_p(a.integ.p)
        # frames up to the checkpoint belong to it only while the run was not restarted since
        same_run = it.provenance.start === pt.provenance.start
        k = same_run ? findlast(t -> !_is_before(a.integ, pt.t, t), a.ts) : nothing
        truncate_history!(a, k === nothing ? 0 : k)
        same_run || (a.start = nothing)
        record!(a)
        it.provenance = copy(pt.provenance)
        _log_intervention!(ctrl, it, _noise_events(a, "rewind")...)
        _reset_watch!(ctrl)
        ctrl.status[] = :paused
        lost = [_count(frames - frame_count(a), "step"), _count(edits - count(_is_edit, it.provenance.events), "edit")]
        ctrl.message[] = "Rewound $(it.label) to $(time_label(a)) = $(_fmt(pt.t))" * (all(isempty, lost) ? "" : "; dropped " * join(filter(!isempty, lost), " and "))
        _publish!(ctrl; follow = true)
        ctrl.param_version[] += 1
    end
    return ctrl
end

"""
    restart!(ctrl) -> ctrl

Run the active item again from its start with its current parameters. Edits of the state are dropped, except
those made at the start itself, such as an initial condition set by a click. The checkpoint stays, so
[`rewind!`](@ref) still brings back what it held.
"""
function restart!(ctrl::LiveController)
    pause!(ctrl)
    lock(ctrl.lock) do
        it = steered_item(ctrl)
        a, o = it.adapter, it.origin
        kept = StateEdit[e for e in it.provenance.events if e isa StateEdit && e.t == o.t]
        u, p = _copy_state(o.u), _start_parameters(it)
        for e in kept, (k, x) in zip(e.indices, e.new)
            u = _with_component(u, k, x)
        end
        initialize = isempty(kept) && !(it.provenance.source isa ForkSource)
        # the initial equations of a ModelingToolkit model are solved for the new parameters
        options = initialize && !isempty(_without_initialization(a.prob)) ? (;) : _consistent_start(a, u, p, o.t)
        options isa String && throw(ArgumentError("$(it.label) cannot restart with the current parameters: $options. Rewind restores the old ones"))
        doubts = _restart!(a, _with_values(o, u, p); initialize, options).doubts
        a.restarted = (; options, doubts)
        a.p_snapshot = _snapshot_p(a.integ.p)
        truncate_history!(a, 0)
        record!(a)
        it.provenance = _restarted(it.provenance, a, kept...)
        _log_intervention!(ctrl, it, _noise_events(a, "restart")...)
        _reset_watch!(ctrl)
        ctrl.status[] = :paused
        ctrl.last_error[] = ""
        ctrl.message[] = "Restarted $(it.label) from $(time_label(a)) = $(_fmt(o.t)) with the current parameters"
        _publish!(ctrl; follow = true)
        ctrl.param_version[] += 1
    end
    return ctrl
end

# Whether a checkpoint is the untouched start of its run.
_is_start(pt::ForkPoint) = pt.t == pt.provenance.start.t && !any(_is_edit, pt.provenance.events)

_is_edit(e::AbstractProvenanceEvent) = e isa Union{ParameterEdit, StateEdit}
_count(n::Integer, what::AbstractString) = n <= 0 ? "" : n == 1 ? "1 $what" : "$n $(what)s"

# Start the run again from `pt` with a new integrator; when that fails, the old one stays as it was. `reinit!` would keep a good
# deal of the old run: the past of a delay problem, the start time that callbacks read, resized caches, unused noise. It also solves the
# initial equations of a ModelingToolkit model again, which only a restart wants (`initialize = true`).
# `options` are added to those of the run. Returns what `_continue_callbacks!` does.
function _restart!(a::IntegratorAdapter, pt::ForkPoint; initialize::Bool = false, options::NamedTuple = (;))
    a.prob isa SciMLBase.AbstractSDDEProblem && throw(ArgumentError("rewinding a stochastic delay problem is not supported"))
    dde = _is_dde(a.prob)
    dde && a.alg === nothing && throw(ArgumentError("rewinding a delay problem needs the algorithm; use inspect(prob, alg)"))
    dde && pt.past === nothing && throw(ArgumentError(NO_DENSE_PAST))
    (fork_rule(a) isa NotForkable || _own_noise(a.prob) !== nothing) && return _reinit!(a, pt)
    own, kwargs = _own_inputs(a)
    kwargs = merge(kwargs, options)
    if _is_implicit_dae(a.prob) && !haskey(kwargs, :initializealg)
        kwargs = merge(kwargs, (; initializealg = _repair_algorithm(a.prob)))
    end
    symbolic = _without_initialization(own)
    prob = SciMLBase.remake(
        own; u0 = _copy_state(pt.u), tspan = _span_from(a.prob, pt.t, tspan_end(a.integ)), p = _own_parameters(a, own, pt.p),
        (initialize ? (;) : symbolic)..., (dde ? (; h = pt.past) : (;))..., (pt.du === nothing ? (;) : (; du0 = copy(pt.du)))...
    )
    # the recorded seed would play the noise from its beginning
    _is_random(a.prob) && (kwargs = merge(kwargs, (; seed = rand(UInt64(1):typemax(UInt64)))))
    storage = RunStorage()
    integ = with_storage(() -> solver_call(CommonSolve.init, a.prob isa SciMLBase.AbstractJumpProblem ? deepcopy(prob) : prob, a.alg; kwargs...), storage)
    integrator_failed(integ) && throw(ArgumentError("the solver found no consistent state to start from (retcode $(Symbol(integ_retcode(integ))))"))
    initialize && !isempty(symbolic) || _repairs_start(integ) || _hold_start!(integ, pt.u, pt.p)
    left = _continue_callbacks!(integ, pt, storage; moved = _is_later(a, pt.t))
    a.integ, a.storage = integ, storage
    return left
end
_repairs_start(integ) = (!isempty(_algebraic_rows(integ)) || _is_implicit_dae(integ.sol.prob)) && _repairs_algebraic(integ)

# Go on from the current time with another state and other parameters, with a new integrator.
function _start_anew!(a::IntegratorAdapter, u, p, options::NamedTuple)
    doubts = _restart!(a, _with_values(fork_point(a), _copy_state(u), p); options).doubts
    a.restarted = (; options, doubts)
    record!(a)
    a.epoch += 1
    return a
end
_is_later(a::IntegratorAdapter, t) = a.prob === nothing || t != _inner_problem(a.prob).tspan[1]

# For runs that cannot be started from a problem, which cannot be forked either, and for given noise, which starts with the problem.
function _reinit!(a::IntegratorAdapter, pt::ForkPoint)
    p = deepcopy(a.integ.p)
    _restore_p!(a.integ, pt.p)      # first: a DAE initializes its algebraic states for these parameters
    try
        with_storage(() -> solver_call(SciMLBase.reinit!, a.integ, _copy_state(pt.u); t0 = pt.t, tf = tspan_end(a.integ), erase_sol = true), a.storage)
    catch
        _restore_p!(a.integ, p)
        rethrow()
    end
    solver_call(SciMLBase.derivative_discontinuity!, a.integ, true)
    return _continue_callbacks!(a.integ, pt, a.storage; moved = _is_later(a, pt.t))
end

# The parameters a run starts again with: those of its start with the edits made since. What callbacks changed on the way is
# not an edit, and they will do it again.
function _start_parameters(it::LiveBranchItem)
    p = deepcopy(it.provenance.start.p)
    for e in it.provenance.events
        e isa ParameterEdit && (p = _with_param(index_provider(it.adapter), p, e.desc.key, e.new))
    end
    return p
end

"""
    can_fork(ctrl; point = nothing) -> Availability

Whether [`fork!`](@ref) can run now, from `point` or from the current state of the active item.
"""
function can_fork(ctrl::LiveController; point::Union{Nothing, ForkPoint} = nothing)
    it = point === nothing ? steered_item(ctrl) : find_item(ctrl.state, point.parent)
    rule = fork_rule(it)
    rule isa NotForkable && return unavailable(rule.reason)
    point === nothing && integrator_finished(it.adapter.integ) &&
        return unavailable("the run has finished, so a fork from here would be empty: fork from its checkpoint")
    return can_fork(rule, it.adapter, point === nothing ? lock(() -> _current_point(ctrl), ctrl.lock) : point)
end

"""
    fork!(ctrl; edits = (), point = nothing, rule = nothing, seed = nothing) -> LiveBranchItem

Continue a run as a new item with `edits` applied, and steer it. `edits` are `name => value` pairs
of tunable parameters or states; `point` defaults to the current state of the active item, and can be a
checkpoint (what [`checkpoint!`](@ref) returned). `rule` overrides the item's [`fork_rule`](@ref), for example
`DAEForkRule(BrownFullBasicInit())`. Other items stay visible until hidden.
"""
function fork!(
        ctrl::LiveController; edits = (), point::Union{Nothing, ForkPoint} = nothing,
        rule::Union{Nothing, AbstractForkRule} = nothing, seed::Union{Nothing, Integer} = nothing
    )
    if point === nothing
        av = can_fork(ctrl)
        av.ok || throw(ArgumentError(av.reason))
    end
    return lock(ctrl.lock) do
        st = ctrl.state
        point === nothing && (point = _current_point(ctrl))
        parent = find_item(st, point.parent)::LiveBranchItem
        r = rule === nothing ? fork_rule(parent) : rule
        plan = plan_fork(r, parent.adapter, point; edits, seed)
        storage = RunStorage()
        integ = with_storage(() -> execute_fork(r, parent.adapter, plan), storage)
        integrator_failed(integ) && throw(ArgumentError("the solver found no consistent state for this fork (retcode $(Symbol(integ_retcode(integ))))"))
        changed = !_repairs_start(integ) && _hold_start!(integ, plan.u, plan.p)
        pause!(ctrl)
        a = _fork_adapter(parent.adapter, integ, merge(parent.adapter.init_kwargs, fork_options(r)), storage)
        doubts, stops = _continue_callbacks!(integ, point, storage; moved = _is_later(parent.adapter, point.t))
        used = !_same_memory(point.memory, parent.origin.memory)
        start = RunStart(plan.t, plan.u, plan.p, plan.seed, _run_options(a), point.event, stops)
        note = r isa DDEForkRule ? "history from $(point.parent)" : ""
        id = _next_item_id(st)
        prov = Provenance(ForkSource(point.parent, point.t, copy(point.provenance), plan.edits; note), start)
        ev = reinit_event(r, parent.adapter, plan, integ)
        ev === nothing || log_event!(prov, ev)
        it = LiveBranchItem(id, string(id), a, prov)
        # a script that solves from the beginning has the callbacks do what they did
        whole = _solves_from_beginning(a, prov)
        changed, used = changed && !whole, used && !whole
        it.doubts = union(parent.doubts, doubts, changed ? ["a callback changes the state or the parameters whenever a run starts: undone here, but not in a script"] : String[], used ? ["a callback of $(point.parent) keeps data that had changed by t = $(_fmt(point.t)): the fork goes on with it, a script may not"] : String[])
        add_item!(st, it)
        _activate!(ctrl, id, "Forked $id from $(point.parent) @ $(time_label(a)) = $(_fmt(point.t)); now steering $id")
        return it
    end
end

"""
    steer!(ctrl, id) -> ctrl

Make item `id` the active item: the one that Step, Play, parameters and click tools act on.
"""
function steer!(ctrl::LiveController, id::Symbol)
    lock(ctrl.lock) do
        find_item(ctrl.state, id)
        ctrl.state.active_item[] === id && return nothing
        pause!(ctrl)
        _activate!(ctrl, id, "Steering $id")
        return nothing
    end
    return ctrl
end

function _activate!(ctrl::LiveController, id::Symbol, msg::AbstractString)
    activate_item!(ctrl.state, id)
    ctrl.status[] = integrator_finished(active_integ(ctrl)) ? :finished : :paused
    ctrl.message[] = msg
    _reset_watch!(ctrl)
    _publish!(ctrl; follow = true)
    ctrl.param_version[] += 1
    return nothing
end

set_item_visible!(ctrl::LiveController, id::Symbol, visible::Bool) =
    lock(() -> set_item_visible!(ctrl.state, id, visible), ctrl.lock)

# --- click tools ---------------------------------------------------------------------------

available_tools(::PhasePortraitCanvas, ::IntegratorAdapter) = AbstractClickTool[InspectTool(), PerturbStateTool(), SetInitialConditionTool()]
available_tools(::FieldSliceCanvas, ::IntegratorAdapter) = AbstractClickTool[InspectTool(), PulseSiteTool()]

tool_applies(::Union{PerturbStateTool, SetInitialConditionTool}, c::PhasePortraitCanvas, ::AbstractItem) =
    length(c.projection) == 2 && all(d -> d.kind === :state, c.projection) ? available() :
    unavailable("needs a 2D projection of two states (Axes in the plot settings)")

"""
    run_tool!(ctrl, canvas, tool, click::Click) -> ToolOutcome

Use a click tool on the steered item: checks [`tool_applies`](@ref), pauses, calls
[`apply_tool!`](@ref) with the lock held, logs the events and shows the newest state.
"""
function run_tool!(ctrl::LiveController, canvas::AbstractDomainCanvas, tool::AbstractClickTool, click::Click)
    av = tool_applies(tool, canvas, steered_item(ctrl))
    if !av.ok
        out = ToolOutcome("$(tool_label(tool)) $(av.reason)"; applied = false)
        _refuse!(ctrl, out.message)
        return out
    end
    pause!(ctrl)
    return lock(ctrl.lock) do
        it = steered_item(ctrl)
        out = apply_tool!(tool, it, canvas, click)::ToolOutcome
        if out.applied
            _log_intervention!(ctrl, it, out.events...)
            ctrl.status[] in (:finished, :error) && !integrator_finished(it.adapter.integ) && (ctrl.status[] = :paused)
        end
        out.applied || return (_refuse!(ctrl, out.message); out)
        ctrl.message[], ctrl.last_error[] = out.message, ""
        _publish!(ctrl; follow = true)
        return out
    end
end

# The current state with the two projected components at the clicked point.
function _clicked_state(it::LiveBranchItem, c::PhasePortraitCanvas, click::Click)
    i1, i2 = (state_component_index(it.adapter, d) for d in c.projection)
    u = _with_component(_with_component(_copy_state(it.adapter.integ.u), i1, click.position[1]), i2, click.position[2])
    return u, [i1, i2], "($(_fmt(click.position[1])), $(_fmt(click.position[2])))"
end

"""
    edit_state!(adapter::IntegratorAdapter, u) -> adapter

Set the state of a live run to `u` and record it, for click tools: call it in [`apply_tool!`](@ref) and return an
event that says what changed.
"""
function edit_state!(a::IntegratorAdapter, u)
    plan = _edit_plan(a, u, a.integ.p)
    plan isa String && throw(ArgumentError(plan))
    plan === nothing ? _set_state!(a.integ, u) : _start_anew!(a, u, a.integ.p, plan)
    record!(a)
    a.epoch += 1
    return a
end

function apply_tool!(::PerturbStateTool, it::LiveBranchItem, c::PhasePortraitCanvas, click::Click)
    a, integ = it.adapter, it.adapter.integ
    u, ks, at = _clicked_state(it, c, click)
    plan = _edit_plan(a, u, integ.p)
    plan isa String && return ToolOutcome("Perturbation rejected: $plan"; applied = false)
    ev = _state_edit(c.projection, integ.t, ks, integ.u, u)
    edit_state!(a, u)
    return ToolOutcome("Perturbed state at $(time_label(a)) = $(_fmt(integ.t)) to $at", ev, _repair_events(integ)...)
end

function apply_tool!(::SetInitialConditionTool, it::LiveBranchItem, c::PhasePortraitCanvas, click::Click)
    a, integ = it.adapter, it.adapter.integ
    u, _, at = _clicked_state(it, c, click)
    start, o = it.provenance.start, it.origin
    p = _start_parameters(it)
    options = _is_implicit_dae(a.prob) ? (;) : _consistent_start(a, u, p, start.t)
    options isa String && return ToolOutcome("Restart rejected: $options"; applied = false)
    doubts = _restart!(a, _with_values(o, u, p); options).doubts
    a.restarted = (; options, doubts)
    truncate_history!(a, 0)
    record!(a)
    it.provenance = _restarted(it.provenance, a, _state_edit(c.projection, start.t, eachindex(u), start.u, u))
    return ToolOutcome("Restarted from $(time_label(a)) = $(_fmt(start.t)) at $at", _noise_events(a, "restart")...)
end

function apply_tool!(::PulseSiteTool, it::LiveBranchItem, ::FieldSliceCanvas, click::Click)
    sel = click.selection
    sel isa SiteSelection || return ToolOutcome("Click a site of the field"; applied = false)
    a, integ = it.adapter, it.adapter.integ
    u = _copy_state(integ.u)
    lo, hi = extrema(u)
    amp = hi > lo ? hi - lo : one(eltype(u))
    u[sel.site...] += amp
    plan = _edit_plan(a, u, integ.p)
    plan isa String && return ToolOutcome("Pulse rejected: $plan"; applied = false)
    k = LinearIndices(u)[sel.site...]
    ev = StateEdit(integ.t, [k], [integ.u[k]], [u[k]], "pulse at $(site_label(sel)) by $(_fmt(amp))")
    edit_state!(a, u)
    return ToolOutcome("Pulsed $(site_label(sel)) by $(_fmt(amp))", ev, _repair_events(integ)...)
end

# The components of `u_new` that differ from `u_old`, labelled with the clicked coordinates.
function _state_edit(projection, t, indices, u_old, u_new)
    ks = [k for k in indices if u_old[k] != u_new[k]]
    names = join([d.label for d in projection], ", ")
    return StateEdit(t, ks, u_old[ks], u_new[ks], "($names) set by click")
end

# Provenance of a run restarted from its start with the state edits `evs`: the current parameters
# hold from the start on, and nothing that happened later remains.
function _restarted(prov::Provenance, a::IntegratorAdapter, evs::StateEdit...)
    s = prov.start
    # the model's own initial equations may have given another state for the new parameters
    u = isempty(evs) ? _copy_state(a.integ.u) : _copy_state(s.u)
    new = Provenance(prov.source, RunStart(s.t, u, s.p, s.seed, s.options, s.event, s.stops))
    for e in prov.events
        e isa ParameterEdit || continue
        log_event!(new, ParameterEdit(s.t, e.desc, param_value(a.integ, s.p, e.desc.key), param_value(a.integ, a.integ.p, e.desc.key)))
    end
    foreach(ev -> log_event!(new, ev), evs)
    return new
end

function Base.close(ctrl::LiveController)
    Threads.atomic_cas!(ctrl.closed, false, true) && return ctrl
    pause!(ctrl)          # a closed run does not say that it is running
    notify(ctrl.wake)
    close_state!(ctrl.state)
    return ctrl
end

Base.show(io::IO, ctrl::LiveController) =
    print(io, "LiveController(status=:", ctrl.status[], ", item ", ctrl.state.active_item[], ", t=", _fmt(active_integ(ctrl).t), ", stride=", ctrl.stride[], ")")
Base.show(io::IO, it::LiveBranchItem) = print(io, "LiveBranchItem(", it.id, ", ", item_source_line(it), ", ", frame_count(it.adapter), " frames)")
Base.show(io::IO, a::IntegratorAdapter) = print(io, "IntegratorAdapter(", frame_count(a), " frames, t = ", _fmt(a.integ.t), ")")
