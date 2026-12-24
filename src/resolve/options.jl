# What a solution says about the options of its solve.

# Runs that were solved again are edited relative to the run they came from.
_root(a::SolutionAdapter) = a.resolving.origin === nothing ? a : a.resolving.origin.adapter

_inner_problem(prob) = prob isa SciMLBase.AbstractJumpProblem ? prob.prob : prob

# A solution made from a jump problem holds only the problem without its jumps.
function _lost_jumps(a::SolutionAdapter)
    a.prob isa SciMLBase.AbstractJumpProblem && return false
    return _has_jumps(algorithm_of(a)) || _has_jumps(first(a.sol.u))
end

_flat(u::AbstractArray) = u
_flat(u) = (u,)

# Positions in the full state of the components that were saved, by their start values: `nothing` when all were, `missing`
# when these do not tell. `saved_components` asks this last.
function _saved_components(a::SolutionAdapter)
    full, saved = _inner_problem(a.prob).u0, first(a.sol.u)
    full isa AbstractArray && length(_flat(saved)) != length(full) || return nothing
    a.sol.t[1] == _inner_problem(a.prob).tspan[1] || return missing
    at = [findall(==(x), vec(full)) for x in _flat(saved)]
    all(i -> length(i) == 1, at) || return missing
    return saved isa AbstractArray ? only.(at) : only(only(at))
end

_has_option(a::SolutionAdapter, ks...) = any(k -> haskey(something(a.resolving.kwargs, (;)), k) || haskey(a.prob.kwargs, k), ks)

# The step of an adaptive method that took even steps, in the number type of the times, or `nothing`. That happens with `adaptive = false, dt = h`, but
# also with `tstops` at every step or by chance, which `baseline_check` tells apart.
function _even_steps(a::SolutionAdapter)
    sol, ts = a.sol, unique(a.sol.t)
    (_has_option(a, :dt, :adaptive, :tstops) || _piecewise_constant(sol, a.prob) || !_is_adaptive(algorithm_of(a))) && return nothing
    accepted, h = _stat(stats_of(a), :naccept), _even_spacing(sol.t)
    (h !== nothing && accepted == length(ts) - 1 >= 5 && (_is_dense(sol) || a.prob isa SciMLBase.AbstractRODEProblem)) || return nothing
    tol = max(1.0e-9, _time_rounding(ts) / h)
    all(x -> isapprox(x, h; rtol = tol), abs.(diff(Float64.(ts)))[1:(end - 1)]) || return nothing
    # a first step that starts at zero is not rounded
    return eltype(ts) <: Float64 ? h : convert(eltype(ts), iszero(ts[1]) ? h : _short_step(h, tol))
end

# How much the difference of two times is off, because they are rounded in their own number type.
_time_rounding(ts) = (T = float(eltype(ts)); T <: AbstractFloat ? 4 * Float64(eps(T)) * maximum(t -> abs(Float64(t)), ts) : 0.0)

# The shortest decimal number within the rounding of a step.
function _short_step(h::Float64, tol::Float64)
    for d in 1:15
        x = round(h; sigdigits = d)
        isapprox(x, h; rtol = tol) && return x
    end
    return h
end

# The keywords that can be read off the saved run: fixed steps, what was saved, and the seed.
# Whatever the caller or the problem gives comes on top. `steps` says how even steps came about: `:adaptive` (by chance),
# `:fixed` or `:stops`.
function _inferred_options(a::SolutionAdapter; steps::Symbol = a.resolving.steps)
    sol, prob = a.sol, a.prob
    has(ks...) = _has_option(a, ks...)
    o = (;)
    ts = Float64.(unique(sol.t))
    accepted = _stat(stats_of(a), :naccept)
    every = accepted > 0 && accepted == length(ts) - 1
    h = _even_spacing(sol.t)
    jumps = _piecewise_constant(sol, prob)
    if !has(:dt) && !jumps && accepted > 0
        if !_is_adaptive(algorithm_of(a))
            dt = abs(ts[end] - ts[1]) / accepted
            o = merge(o, (; dt = h !== nothing && isapprox(dt, h; rtol = 0.5 / accepted) ? h : dt))
        elseif steps !== :adaptive && (even = _even_steps(a)) !== nothing
            o = merge(o, steps === :stops ? (; tstops = sol.t[2:(end - 1)]) : (; adaptive = false, dt = even))
        end
    end
    if !has(:saveat, :save_everystep, :save_on) && !(jumps || _is_dense(sol))
        # evenly spaced times of adaptive steps are a saving grid, whatever the number of the steps
        if every && (h === nothing || haskey(o, :dt) || prob isa SciMLBase.AbstractRODEProblem)
            prob isa SciMLBase.AbstractRODEProblem || has(:dense) || (o = merge(o, (; dense = false)))
        else
            o = merge(o, _saved_times(a, ts, h))
        end
    end
    if !has(:save_idxs)
        idxs = saved_components(a)
        idxs === nothing || idxs === missing || (o = merge(o, (; save_idxs = idxs)))
    end
    if _is_random(prob) && !has(:seed)
        # a noise process given with the problem is seeded, too
        seed = something(_solution_seed(sol), _own_noise(prob) === nothing ? a.resolving.seed : Some(nothing))
        seed === nothing || (o = merge(o, (; seed)))
    end
    return o
end

# The distance of evenly spaced times, or `nothing`. The last one may be shorter, at the end of the run, and an
# event adds its time twice, off any grid.
function _even_spacing(ts)
    grid = Float64[t for (i, t) in enumerate(ts) if (i == 1 || ts[i - 1] != t) && (i == length(ts) || ts[i + 1] != t)]
    length(grid) >= 3 || return nothing
    steps = abs.(diff(grid))
    tol = max(1.0e-6, _time_rounding(ts) / steps[1])
    even = tol < 0.01 && all(x -> isapprox(x, steps[1]; rtol = tol), steps[1:(end - 1)]) && steps[end] <= steps[1] * (1 + tol)
    return even ? steps[1] : nothing
end

_is_dense(sol) = hasproperty(sol, :dense) && sol.dense === true

function _saved_times(a::SolutionAdapter, ts::Vector{Float64}, h)
    t0, t1 = Float64.(_inner_problem(a.prob).tspan)
    k = h === nothing ? NaN : abs(ts[1] - t0) / h
    ended = SciMLBase.successful_retcode(a.sol) && a.sol.retcode != SciMLBase.ReturnCode.Terminated
    if abs(k - round(k)) < 1.0e-6
        o = (; saveat = h)
        ts[1] == t0 || (o = merge(o, (; save_start = false)))
        ended && ts[end] != t1 && (o = merge(o, (; save_end = false)))
        return o
    end
    # another run may last longer than one that was stopped early
    if !ended && length(ts) > 1 && isfinite(t1)
        step = (ts[end] - ts[1]) / (length(ts) - 1)
        append!(ts, collect(ts[end]:step:t1)[2:end])
        ts[end] == t1 || push!(ts, t1)
    end
    return (; saveat = ts)
end

_solve_options(a::SolutionAdapter) = merge(_inferred_options(a), something(a.resolving.kwargs, (;)))

# A private copy of the problem and the caller's keywords, copied together so that a callback and the
# model go on sharing what they share. Taken from a copy made once, which no solve ever touches.
function _fresh_inputs(a::SolutionAdapter)
    rs = a.resolving
    return lock(rs.lock) do
        rs.pristine === nothing && (rs.pristine = deepcopy((_unwrapped(a.prob), something(rs.kwargs, (;)))))
        deepcopy(rs.pristine)
    end
end

# `solve` wraps the functions of a problem in `FunctionWrapper`s, which keep calling the original
# function after a `deepcopy`: copies would share the caches a model may write to.
function _unwrapped(prob)
    (prob isa SciMLBase.AbstractJumpProblem || !hasproperty(prob, :f)) && return prob
    f = prob.f
    hasfield(typeof(f), :f) || return prob
    raw = SciMLBase.unwrapped_f(f.f)
    noisy = hasfield(typeof(f), :g)
    raw_g = noisy ? SciMLBase.unwrapped_f(f.g) : nothing
    raw === f.f && (!noisy || raw_g === f.g) && return prob
    noisy || return SciMLBase.remake(prob; f = SciMLBase.remake(f; f = raw))
    f = SciMLBase.remake(f; f = raw, g = raw_g)
    return SciMLBase.remake(prob; f, g = f.g)
end

# Solve `prob`, which this call may change. The solver's own warnings are left out: the return code and
# the message of the outcome say the same, and a dragged slider would repeat them.
function _solve_stoppable(a::SolutionAdapter, prob, options::NamedTuple, signal::StopSignal)
    stop = SciMLBase.DiscreteCallback(signal, SciMLBase.terminate!; save_positions = (false, false))
    joined(cb) = cb === nothing ? stop : SciMLBase.CallbackSet(cb, stop)
    solver = a.resolving.solver
    sol = Logging.with_logger(Logging.NullLogger()) do
        solver === nothing || return solver(
            prob isa SciMLBase.AbstractJumpProblem ? prob :
                SciMLBase.remake(prob; callback = joined(get(prob.kwargs, :callback, nothing)))
        )
        solver_call(CommonSolve.solve, prob, algorithm_of(a); options..., callback = joined(get(options, :callback, nothing)))
    end
    sol isa SciMLBase.AbstractTimeseriesSolution || throw(ArgumentError("`resolve` must return a solution, got $(typeof(sol))"))
    return sol
end
