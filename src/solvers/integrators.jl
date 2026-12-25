# Reads and changes what integrators keep. Solvers do not agree on their fields, and an integrator of another package may have only the
# few that the guide asks for, so every field beyond `u`, `p`, `t`, `dt` is looked up here and nowhere else.

_integ_sol(integ) = hasproperty(integ, :sol) ? integ.sol : nothing
_integ_stats(integ) = hasproperty(integ, :stats) ? integ.stats : nothing
# An option of the solver, or `default` for an integrator without it.
_integ_option(integ, k::Symbol, default = nothing) = hasproperty(integ, :opts) && hasproperty(integ.opts, k) ? getproperty(integ.opts, k) : default

# An integrator of a jump problem only holds the problem inside it, and the jumps as callbacks.
function _integ_problem(integ)
    any(_has_jumps, _all_callbacks_of(integ)) && return solver_call(jump_problem, integ)
    # a leaping method keeps its jumps in a process of its own, from which they cannot be read
    hasproperty(integ, :P) && integ.P !== nothing && return nothing
    sol = _integ_sol(integ)
    return sol !== nothing && hasproperty(sol, :prob) ? sol.prob : nothing
end
function _integ_alg(integ)
    hasproperty(integ, :alg) && return integ.alg
    sol = _integ_sol(integ)
    return sol !== nothing && hasproperty(sol, :alg) ? sol.alg : nothing
end

"""
    integ_retcode(integ)

Return code of a live integrator (`integ.retcode` where present, else `integ.sol.retcode`).
"""
integ_retcode(integ) = hasproperty(integ, :retcode) ? integ.retcode :
    (hasproperty(integ, :sol) && hasproperty(integ.sol, :retcode) ? integ.sol.retcode : SciMLBase.ReturnCode.Default)

function tspan_end(integ)
    sol = _integ_sol(integ)
    sol !== nothing && hasproperty(sol, :prob) && return Float64(sol.prob.tspan[2])
    return Inf
end

# Runs can go backwards in time: whether the run reaches `s` before `t`.
_runs_backwards(integ) = hasproperty(integ, :tdir) ? integ.tdir < 0 :
    (sol = _integ_sol(integ); sol !== nothing && hasproperty(sol, :prob) && sol.prob.tspan[2] < sol.prob.tspan[1])
_is_before(integ, s::Real, t::Real) = _runs_backwards(integ) ? s > t : s < t

"""
    integrator_finished(integ) -> Bool

`true` when the integrator reached its final time or failed. Note that `step!` sets the
retcode to `Success` after every successful step, so completion is decided by time and only
non-successful retcodes and `terminate!` count as termination.
"""
integrator_failed(integ) = (rc = integ_retcode(integ); !(rc == SciMLBase.ReturnCode.Default || SciMLBase.successful_retcode(rc)))

function integrator_finished(integ)
    (integrator_failed(integ) || integ_retcode(integ) == SciMLBase.ReturnCode.Terminated) && return true
    tf = tspan_end(integ)
    isfinite(tf) || return false
    left = _runs_backwards(integ) ? Float64(integ.t) - tf : tf - Float64(integ.t)
    return left <= eps(max(abs(tf), 1.0)) * 16
end

# `calck = false` leaves the stages the interpolant needs uncomputed
function _can_interpolate(integ)
    hasproperty(integ, :opts) && hasproperty(integ.opts, :calck) && !integ.opts.calck && return false
    return !(hasproperty(integ, :uprev) && integ.uprev isa AbstractArray && integ.uprev === integ.u)
end

# --- the last event -----------------------------------------------------------------------

"""
    EventMark(callback, item, error, mask)

The event the last step ended on, as solvers keep it so that the next step does not find it again: the number of the
continuous callback, the component of a vector callback, the value of the condition, and the components that
fired together.
"""
struct EventMark
    callback::Int
    item::Int
    error::Any
    mask::Vector{Int8}
end

function _event_mark(integ)
    all(k -> hasproperty(integ, k), (:event_last_time, :vector_event_last_time, :last_event_error)) || return nothing
    iszero(integ.event_last_time) && return nothing
    mask = _event_mask(integ)
    return EventMark(integ.event_last_time, integ.vector_event_last_time, integ.last_event_error, mask === nothing ? Int8[] : Int8.(mask))
end

function _event_mask(integ)
    c = hasproperty(integ, :callback_cache) ? integ.callback_cache : nothing
    return c !== nothing && hasproperty(c, :simultaneous_events) ? c.simultaneous_events : nothing
end

# Whether the solver tells which event the last step ended on, or cannot have events. These fields are not public: with a solver
# that names them otherwise, a run started at an event could have that event once more.
function _tells_events(integ)
    events = filter(c -> c isa SciMLBase.AbstractContinuousCallback, _all_callbacks_of(integ))
    isempty(events) && return true
    any(c -> c isa SciMLBase.VectorContinuousCallback, events) && _event_mask(integ) === nothing && return false
    return all(k -> hasproperty(integ, k), (:event_last_time, :vector_event_last_time, :last_event_error))
end
_untold_event(t) = "the solver does not tell whether an event took place at t = $(_fmt(t)): a run that starts there can have it once more"

# Tell a new or restarted integrator that it starts at `mark`, or at no event.
function _set_event!(integ, mark::Union{Nothing, EventMark})
    hasproperty(integ, :event_last_time) || return nothing
    mark === nothing && (integ.event_last_time = 0; return nothing)
    integ.event_last_time = mark.callback
    integ.vector_event_last_time = mark.item
    integ.last_event_error = mark.error
    mask = _event_mask(integ)
    mask === nothing || length(mask) != length(mark.mask) || copyto!(mask, mark.mask)
    return nothing
end

# The number of the continuous callback whose event ended the last step, or 0.
_last_event(integ) = hasproperty(integ, :event_last_time) ? Int(integ.event_last_time) : 0

# Two times that differ by rounding only. Solvers can find an event a second time at such a distance (OrdinaryDiffEq.jl issue
# 5497). In 354 runs with that defect it was at most 100 `eps`; in 846 right ones, events were at least 10^13 `eps` apart.
_same_moment(s::Real, t::Real) = (T = float(promote_type(typeof(s), typeof(t))); abs(s - t) <= 1000 * eps(max(abs(T(s)), abs(T(t)))))
_repeated_event(t) = "the solver found an event twice at t = $(_fmt(t)): the run may be wrong from there on. Vector conditions that reach zero " *
    "together need the same scale (OrdinaryDiffEq.jl issue 5497)"

# --- stops ---------------------------------------------------------------------------------

# The times at which the run still has to stop, after its current one.
function _later_stops(integ)
    ts = if hasproperty(integ, :opts) && hasproperty(integ.opts, :tstops) && hasproperty(integ.opts.tstops, :valtree)
        Float64[_stop_time(x) * (hasproperty(integ, :tdir) ? integ.tdir : 1) for x in integ.opts.tstops.valtree]
    elseif hasproperty(integ, :tstops) && integ.tstops isa AbstractVector{<:Real} && hasproperty(integ, :tstops_idx)
        Float64.(integ.tstops[integ.tstops_idx:end])
    else
        Float64[]
    end
    return sort!(filter!(t -> isfinite(t) && _is_before(integ, Float64(integ.t), t) && _is_before(integ, t, tspan_end(integ)), unique(ts)))
end
_stop_time(x) = x isa Real ? Float64(x) : NaN

# --- changes from outside ------------------------------------------------------------------

# Tell the solver that the state or the parameters were changed from outside.
function _edited!(integ)
    solver_call(SciMLBase.derivative_discontinuity!, integ, true)
    solver_call(reset_jumps!, integ)
    _is_partitioned(integ) && _refresh_derivative!(integ)
    return nothing
end

# Symplectic solvers go on from the derivative of their last step and do not compute it again after a change.
_is_partitioned(integ) = hasproperty(integ, :fsallast) && hasproperty(integ, :f) && integ.f isa SciMLBase.DynamicalODEFunction
function _refresh_derivative!(integ)
    if SciMLBase.isinplace(integ.f)
        integ.f(integ.fsallast, integ.u, integ.p, integ.t)
    else
        integ.fsallast = integ.f(integ.u, integ.p, integ.t)
    end
    return nothing
end

# --- options of an integrator made by the caller ------------------------------------------

const _READ_OPTIONS = (
    :dtmax, :dtmin, :maxiters, :force_dtmin, :isoutofdomain, :unstable_check, :internalnorm, :failfactor, :gamma, :qmin, :qmax,
    :qsteady_min, :qsteady_max, :controller, :stage_limiter!, :step_limiter!,
)
# only stored results and messages depend on these, or they change while the run goes on
const _IGNORED_OPTIONS = (
    :save_everystep, :save_idxs, :saveat, :saveat_cache, :save_on, :save_start, :save_end, :save_end_user, :save_discretes, :dense,
    :calck, :progress, :progress_steps, :progress_name, :progress_message, :progress_id, :timeseries_errors, :dense_errors, :verbose,
    :advance_to_tstop, :stop_at_next_tstop, :userdata, :tstops, :d_discontinuities, :callback, :abstol, :reltol, :delta,
)

# Tolerances or fixed steps, which every solver knows.
function _step_options(integ)
    hasproperty(integ, :opts) || return (;)
    o = integ.opts
    # solvers of Sundials are always adaptive and do not say so
    hasproperty(o, :adaptive) || hasproperty(o, :reltol) || return (;)
    !hasproperty(o, :adaptive) || o.adaptive || return hasproperty(integ, :dt) ? merge(_is_adaptive(_integ_alg(integ)) ? (; adaptive = false) : (;), (; dt = Float64(integ.dt))) : (;)
    return NamedTuple(k => (v = getproperty(o, k); v isa Real ? Float64(v) : v) for k in (:abstol, :reltol) if getproperty(o, k) isa Union{Real, AbstractArray{<:Real}})
end

# `all` without those of `own`. The integrator may be a copy, and its callbacks may have changed their data since, so they are
# found by their functions, the ones with equal data first.
function _other_callbacks(all::Vector, own::Vector)
    kind(c) = (typeof(_plain(c.condition)), typeof(_plain(c.affect!)))
    rest = collect(Any, all)
    for c in own
        i = findfirst(x -> kind(x) == kind(c) && _same_memory([_mutable_data(x)], [_mutable_data(c)]), rest)
        i === nothing && (i = findfirst(x -> kind(x) == kind(c), rest))
        i === nothing || deleteat!(rest, i)
    end
    return rest
end

"""
    _read_options(integ, prob, alg) -> (keywords, unknown)

The keywords an integrator was made with, as far as it tells: whatever differs from a new integrator of the same
problem. `unknown` names options that still differ when a new one gets these keywords.
"""
function _read_options(@nospecialize(integ), @nospecialize(prob), @nospecialize(alg))
    kw = _step_options(integ)
    (prob === nothing || alg === nothing || !hasproperty(integ, :opts)) && return kw, Symbol[]
    o = integ.opts
    own = hasproperty(prob, :kwargs) && haskey(prob.kwargs, :callback) ? _all_callbacks(prob.kwargs[:callback]) : Any[]
    given = _other_callbacks(filter(!_has_jumps, _plain_callback.(_all_callbacks_of(integ))), own)
    isempty(given) || (kw = merge(kw, (; callback = SciMLBase.CallbackSet(given...))))
    fresh(kw) = with_storage(() -> solver_call(CommonSolve.init, deepcopy(prob), alg; kw...).opts, RunStorage())
    try
        new = fresh(kw)
        for (k, cache) in ((:tstops, :tstops_cache), (:d_discontinuities, :d_discontinuities_cache))
            hasproperty(o, cache) || continue
            t = getproperty(o, cache)
            isempty(t) || _same_data(t, getproperty(new, cache)) || (kw = merge(kw, NamedTuple{(k,)}((collect(Float64, t),))))
        end
        for k in _READ_OPTIONS
            hasproperty(o, k) && hasproperty(new, k) && !_same_data(getproperty(o, k), getproperty(new, k)) &&
                (kw = merge(kw, NamedTuple{(k,)}((getproperty(o, k),))))
        end
        new = fresh(kw)
        names = filter(k -> !(k in _IGNORED_OPTIONS) && !endswith(String(k), "_cache"), collect(propertynames(o)))
        return kw, Symbol[k for k in names if !hasproperty(new, k) || !_same_data(getproperty(o, k), getproperty(new, k))]
    catch e
        e isa InterruptException && rethrow()
        return kw, [:other]
    end
end
