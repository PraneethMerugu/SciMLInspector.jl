# The solver's steps, for the step size plot.

"""
    StepSizes(t, dt, rejected_in, rejected, events, known)

The accepted steps of a run, from `step_sizes`.

- `t`, `dt`: the time each step ended at and its size, always positive. Empty when `known.ok` is `false`.
- `rejected_in`: the rejected attempts during each step, or `nothing`. A solver only counts them, so
  only a live run, which reads the count after every step, knows where they were.
- `rejected`: their number: in the whole run for a saved one, in the steps `t` for a live one. `nothing`
  when the solver does not say.
- `events`: the times at which the state jumped.
- `known`: an [`Availability`](@ref) with the reason when the steps are not known.
"""
struct StepSizes
    t::Vector{Float64}
    dt::Vector{Float64}
    rejected_in::Union{Nothing, Vector{Int}}
    rejected::Union{Nothing, Int}
    events::Vector{Float64}
    known::Availability
end
_no_steps(reason; rejected = nothing, events = Float64[]) = StepSizes(Float64[], Float64[], nothing, rejected, events, unavailable(reason))

"""
    step_sizes(adapter) -> StepSizes

The accepted steps of a saved or live run, with its events.

A saved run has them when every step was saved, which is judged by comparing the saved times with the number of
accepted steps. Its events are the times saved twice, before and after a callback; one that saves only
once or not at all cannot be seen, and one that saves twice is listed even if it changed nothing. A live run has the
steps it still keeps. Its events are the times at which a callback or an edit changed the state or the parameters.
"""
step_sizes(::AbstractRunAdapter) = _no_steps("only a saved or live run of one model has solver steps")

const _JUMP_STEPS = "a jump or discrete process moves from event to event, without solver steps"

function step_sizes(a::SolutionAdapter)
    sol, stats = a.sol, stats_of(a)
    _piecewise_constant(sol, a.prob) && return _no_steps(_JUMP_STEPS)
    raw = Float64.(sol.t)
    events = unique(raw[i] for i in 2:length(raw) if raw[i] == raw[i - 1])
    ts, accepted = unique(raw), _stat(stats, :naccept)
    accepted > 0 || return _no_steps("the solution does not say how many steps the solver took"; events)
    rejected = _stat(stats, :nreject)
    unknown(reason) = _no_steps(reason; rejected, events)
    _is_dense(sol) || !_is_adaptive(algorithm_of(a)) || _even_spacing(raw) === nothing ||
        return unknown("the saved times are evenly spaced (`saveat`), so they are not the steps of the solver")
    # without the start or the end (`save_start`, `save_end = false`) one time is missing, but known
    if length(ts) == accepted && a.prob !== nothing
        t0, t1 = Float64.(a.prob.tspan)
        ts[1] != t0 ? pushfirst!(ts, t0) : ts[end] != t1 && sol.retcode == SciMLBase.ReturnCode.Success && push!(ts, t1)
    end
    saved = length(ts) - 1
    saved < accepted && return unknown("not every step was saved: $(length(raw)) saved times for $accepted steps (`saveat` or `save_everystep = false`)")
    saved > accepted && return unknown("times between the steps were saved, too (`saveat`): $(length(raw)) saved times for $accepted steps")
    return StepSizes(ts[2:end], abs.(diff(ts)), nothing, rejected, events, available())
end

function step_sizes(a::IntegratorAdapter)
    _piecewise_constant(nothing, a.prob) && return _no_steps(_JUMP_STEPS)
    ts, n = a.ts, length(a.ts)
    events = Float64[ts[i] for i in 2:n if a.ps[i] !== a.ps[i - 1] || !_same_state(a.steps[i].us[end], a.us[i])]
    counts = _integ_stats(a.integ) !== nothing
    return StepSizes(ts[2:n], abs.(diff(ts)), counts ? a.rejected[2:n] : nothing, counts ? sum(a.rejected; init = 0) : nothing, events, available())
end
