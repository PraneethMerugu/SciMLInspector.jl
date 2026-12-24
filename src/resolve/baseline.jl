# The unchanged problem, solved again: does it give the run?

"""
    BaselineResult(status, mismatch, t, message, duration)

What solving the unchanged problem gave. `status` is `:identical` (up to rounding: the options are
those of the run), `:close` (no visible difference), `:differs`, `:failed` or `:timeout`. `mismatch` is
the largest difference over the saved times, as a share of the range of that component, and `t` its time.
`duration` is in seconds.
"""
struct BaselineResult
    status::Symbol
    mismatch::Float64
    t::Float64
    message::String
    duration::Float64
end

const IDENTICAL_MISMATCH = 1.0e-9
const CLOSE_MISMATCH = 1.0e-3        # half a pixel on a plot 500 pixels high

# What to do when the unchanged problem does not give the run.
_advice(a::SolutionAdapter) = !_options_given(a) ? _GIVE_OPTIONS :
    "An option may be missing, or a callback changed the parameters or remembers the first solve. Then make both anew: `inspect(prob, sol; solve_kwargs = ...)`"
const _GIVE_OPTIONS = "Pass what was given to `solve`, for example `inspect(sol; solve_kwargs = (; reltol = 1e-8, callback = cb))`, or `solve_kwargs = (;)` when nothing was"

"""
    baseline_check(adapter; signal = StopSignal(time_limit = 30), force = false) -> Union{Nothing, BaselineResult}

Solve the unchanged problem and compare it with the run at its saved times. The result is kept, for
all sessions of a view; `force = true` checks again. `nothing` when `signal` was stopped.
"""
function baseline_check(a::SolutionAdapter; signal::StopSignal = StopSignal(; time_limit = 30), force::Bool = false)
    a = _root(a)
    rs = a.resolving
    force || rs.baseline === nothing || return rs.baseline
    why = _obstacle(a)
    why === nothing || throw(ArgumentError(why))
    # even steps have several explanations: take the one that did the same work, else the first that gives the run
    guesses = rs.solver !== nothing || _even_steps(a) === nothing ? (:unknown,) : (:adaptive, :fixed, :stops)
    best = nothing
    for steps in guesses
        b, work = _solve_unchanged(a, steps, signal)
        b === nothing && return nothing
        passed = b.status in (:identical, :close)
        same = passed && work == _stat(stats_of(a), :nf)
        (best === nothing || same || (passed && !(best[1].status in (:identical, :close)))) && (best = (b, steps))
        (same || b.status === :timeout) && break
    end
    rs.steps = best[2]
    rs.baseline = best[1]
    return best[1]
end

# `(result, evaluations of the model)`; the result is `nothing` when stopped by the user.
function _solve_unchanged(a::SolutionAdapter, steps::Symbol, signal::StopSignal)
    t0 = time()
    return try
        prob, given = _fresh_inputs(a)
        sol = _check!(signal) ? nothing : _solve_stoppable(a, prob, merge(_inferred_options(a; steps), given), signal)
        signal.fired === :cancelled && return nothing, 0
        signal.fired === :timeout && return BaselineResult(:timeout, NaN, NaN, "solving the unchanged problem took longer than $(_fmt(time() - t0)) s and was stopped", time() - t0), 0
        _compare_baseline(a, sol, time() - t0), _stat(hasproperty(sol, :stats) ? sol.stats : nothing, :nf)
    catch e
        e isa InterruptException && rethrow()
        BaselineResult(:failed, NaN, NaN, "the unchanged problem could not be solved again: $(_solve_error(e)). $(_advice(a))", time() - t0), 0
    end
end

"""
    baseline_passed(adapter) -> Bool

Whether the options in use are known to reproduce the run.
"""
baseline_passed(a::SolutionAdapter) = (b = _root(a).resolving.baseline; b !== nothing && b.status in (:identical, :close))

function _compare_baseline(a::SolutionAdapter, sol, duration)
    old = a.sol
    differs(msg; m = Inf, t = NaN) = BaselineResult(:differs, m, t, "$msg. $(_advice(a))", duration)
    ending(s) = "ended at t = $(_fmt(s.t[end])) ($(Symbol(s.retcode)))"
    # the end counts by itself: a delay problem stopped by a callback still reports `Success`
    if old.retcode != sol.retcode || abs(old.t[end] - sol.t[end]) > 1.0e-3 * abs(old.t[end] - old.t[1])
        return differs("the run $(ending(old)), but the unchanged problem solved again $(ending(sol))"; t = Float64(min(old.t[end], sol.t[end])))
    end
    m, t, n = _largest_difference(old, sol, a.field)
    n < length(unique(old.t)) / 2 && return differs("the unchanged problem solved again has other saved times, so it cannot be compared")
    m <= IDENTICAL_MISMATCH && return BaselineResult(:identical, m, t, "the unchanged problem gives the same run", duration)
    m <= CLOSE_MISMATCH && return BaselineResult(:close, m, t, "the unchanged problem gives the same run within $(_percent(m)) of its range", duration)
    noise = _is_random(a.prob) && _solution_seed(old) === nothing && !haskey(something(a.resolving.kwargs, (;)), :seed)
    return differs(
        "the unchanged problem solved again differs by up to $(_percent(m)) of the range, at t = $(_fmt(t))" *
            (noise ? ", as expected with another seed" : ""); m, t
    )
end
_percent(x) = x <= 1 ? "$(_fmt(100x; d = 2))%" : "more than 100%"

# (largest difference, its time, compared times). Each component is measured by how far it moves in the
# run; sites of a field share the largest value of the field as their floor. What is tiny beside the rest is rounding.
function _largest_difference(old, new, field::Bool)
    ref = [vec(collect(_flat(u))) for u in old.u]
    # a callback can change how many components there are
    size_, moved, start = zeros(maximum(length, ref)), zeros(maximum(length, ref)), Any[]
    for u in ref
        append!(start, view(u, (length(start) + 1):length(u)))
        for (k, x) in enumerate(u)
            size_[k] = max(size_[k], _magnitude(x))
            moved[k] = max(moved[k], _magnitude(x - start[k]))
        end
    end
    field && fill!(size_, maximum(size_; init = 0.0))
    scale = max.(moved, 1.0e-4 .* size_, 1.0e-10 * maximum(size_; init = 0.0), floatmin(Float64))
    rounding = 2 * eps() * maximum(size_; init = 0.0)
    best, at, n = 0.0, NaN, 0
    for (i, v) in _matching_states(old, new)
        w = collect(_flat(v))
        length(w) == length(ref[i]) || return Inf, Float64(old.t[i]), length(old.t)
        n += 1
        for (x, y, s) in zip(ref[i], w, scale)
            d = isequal(x, y) || abs(x - y) <= rounding ? 0.0 : (e = abs(x - y) / s; isnan(e) ? Inf : Float64(e))
            d > best && ((best, at) = (d, Float64(old.t[i])))
        end
    end
    return best, at, n
end
_magnitude(x) = isfinite(x) ? Float64(abs(x)) : 0.0

# `(frame of old, state of new)` at the same times. A time recorded more than once (before and after an event) is
# compared by its last state, when both runs have it more than once: the event itself may move by rounding.
function _matching_states(old, new)
    tiny = 1.0e-12 * abs(old.t[end] - old.t[1])
    length(old.t) == length(new.t) && all(((x, y),) -> abs(x - y) <= tiny, zip(old.t, new.t)) && return [(i, new.u[i]) for i in eachindex(old.t)]
    twice(ts) = Set{Any}(ts[i] for i in 2:length(ts) if ts[i] == ts[i - 1])
    twice_old, twice_new = twice(old.t), twice(new.t)
    frame = Dict{Any, Int}(t => i for (i, t) in enumerate(new.t))
    lo, hi = extrema((new.t[1], new.t[end]))
    dense = _is_dense(new)
    out = Tuple{Int, Any}[]
    for (i, t) in enumerate(old.t)
        ((t in twice_old) != (t in twice_new) || (i < length(old.t) && old.t[i + 1] == t) || !(lo <= t <= hi)) && continue
        haskey(frame, t) ? push!(out, (i, new.u[frame[t]])) : dense && push!(out, (i, new(t)))
    end
    return out
end

"""
    baseline_faithfulness(adapter) -> Union{Nothing, Faithfulness}

`Exact` when solving the unchanged problem has reproduced the run up to rounding, less when it only came close, and
`nothing` when it was not solved or gave another run: then nothing is known about the options.
"""
function baseline_faithfulness(a::SolutionAdapter)
    a.resolving.origin === nothing && baseline_passed(a) || return nothing
    f = _recipe_faithfulness(a, _solve_options(a))
    b = a.resolving.baseline
    return combine(f, Faithfulness(b.status === :identical ? Exact : _options_given(a) ? Unverified : AssumedOptions; caveats = [b.message]))
end
