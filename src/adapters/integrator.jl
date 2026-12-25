# Built-in adapter for one live `DEIntegrator` with its recorded `(t, u, p)` history.

_copy_state(u::AbstractArray) = copy(u)
_copy_state(u) = deepcopy(u)
_snapshot_p(p::AbstractArray{<:Number}) = copy(p)
_snapshot_p(p) = isbits(p) ? p : deepcopy(p)

# Whether two parameter objects hold the same values. What cannot be compared (functions, deep nesting)
# counts as the same.
_same_p(a, b, depth = 4) = a === b || depth == 0 || _same_fields(a, b, depth)
_same_p(a::Union{Number, AbstractString, Symbol}, b, depth = 4) = isequal(a, b)
_same_p(a::Function, b, depth = 4) = true
_same_p(a::AbstractArray{<:Number}, b, depth = 4) =
    a === b || (b isa AbstractArray{<:Number} && axes(a) == axes(b) && mapreduce(isequal, &, a, b; init = true))
_same_p(a::Union{AbstractArray, Tuple, NamedTuple}, b, depth = 4) = a === b ||
    (typeof(a) === typeof(b) && length(a) == length(b) && (depth == 0 || all(((x, y),) -> _same_p(x, y, depth - 1), zip(a, b))))
_same_p(a::AbstractDict, b, depth = 4) = a === b || (typeof(a) === typeof(b) && isequal(a, b))
_same_fields(a, b, depth) = typeof(a) === typeof(b) && all(1:fieldcount(typeof(a))) do i
    isdefined(a, i) == isdefined(b, i) && (!isdefined(a, i) || _same_p(getfield(a, i), getfield(b, i), depth - 1))
end

function _copy_stats(s)
    s === nothing && return nothing
    return (; naccept = _stat(s, :naccept), nreject = _stat(s, :nreject), nf = _stat(s, :nf))
end
_stat(s, f::Symbol) = (s !== nothing && hasproperty(s, f)) ? Int(getproperty(s, f)) : 0

# How one step ran, for drawing: times from the previous frame to this one with the states there, and the
# parameters the step used. It ends in the state the solver reached, so an edit of the frame afterwards
# shows as a break and not as motion.
struct StepCurve
    ts::Vector{Float64}
    us::Vector{Any}
    p::Any
end
const NO_STEP = StepCurve(Float64[], Any[], nothing)   # of the first frame
const STEP_POINTS = 8                                  # interpolated points per step (a power of 2)
const CURVE_POINTS = 1500                              # a long run is drawn with fewer points per step

"""
    IntegratorAdapter(integ; prob = integ.sol.prob, alg = integ.alg, max_history = 20_000)

Adapter over one live `SciMLBase.DEIntegrator`. Frames are the recorded history;
[`LiveController`](@ref) advances the integrator and records them, each with the curve of the step that
led to it (`steps`, used only for drawing). The integrator is the field `integ`; it needs `u`, `p`, `t`, `dt`,
`alg` and `sol.prob`, and methods of `step!`, `derivative_discontinuity!`. Rewinding makes a new one with `init`, as forks do, or calls `reinit!` where a run cannot be forked. `trimmed` is the time of the oldest kept frame once
`max_history` dropped earlier ones, and `start` then keeps the first of them.
"""
mutable struct IntegratorAdapter <: AbstractRunAdapter
    integ::Any
    storage::RunStorage
    ts::Vector{Float64}
    us::Vector{Any}
    ps::Vector{Any}
    steps::Vector{StepCurve}
    rejected::Vector{Int}       # rejected attempts during the step to each frame, where the solver counts them
    nreject::Int                # the solver's own count at the last frame
    p_snapshot::Any
    stats_baseline::Any
    epoch::Int  # bumped whenever existing history entries are removed or rewritten
    trimmed::Union{Nothing, Float64}
    start::Any  # `(; t, u, p)` of the first frame once it was dropped, see `start_frame`
    catalog::Vector{SymbolDescriptor}
    field::Bool
    prob::Any
    alg::Any
    init_kwargs::NamedTuple
    unknown_options::Vector{Symbol}  # of an integrator made by the caller
    restarted::Any  # `(; options, doubts)` when an edit made a new integrator, until it is logged
    events_now::Vector{Int}     # callbacks that had an event at the current time
    repeated::Vector{Float64}   # times at which one of them had another
    max_history::Int
    invariants::Vector{String}
    series_cache::Dict{SymbolDescriptor, Tuple{Int, Vector{Float64}}}
    step_cache::Dict{SymbolDescriptor, Tuple{Int, Vector{Vector{Float64}}}}
end

function IntegratorAdapter(
        integ::SciMLBase.DEIntegrator;
        prob = _integ_problem(integ), alg = _integ_alg(integ), init_kwargs = nothing,
        max_history::Integer = 20_000, invariants = String[], catalog = nothing, storage::RunStorage = _storage_here(integ)
    )
    kw, unknown = init_kwargs === nothing ? _read_options(integ, prob, alg) : (NamedTuple(init_kwargs), Symbol[])
    return _integrator_adapter(integ, prob, alg, kw, Int(max_history), String[string(s) for s in invariants], catalog, unknown, storage)
end

# Compiled once and not for every type of problem.
function _integrator_adapter(
        @nospecialize(integ), @nospecialize(prob), @nospecialize(alg), @nospecialize(init_kwargs),
        max_history::Int, invariants::Vector{String}, catalog::Union{Nothing, Vector{SymbolDescriptor}} = nothing,
        unknown::Vector{Symbol} = Symbol[], storage::RunStorage = RunStorage()
    )
    catalog === nothing && (catalog = _name_real_parts(sciml_catalog(integ, integ.u, integ.p), integ.u))
    a = IntegratorAdapter(
        integ, storage, Float64[], Any[], Any[], StepCurve[], Int[], 0, _snapshot_p(integ.p), nothing, 0, nothing, nothing,
        catalog, any(d -> d.kind === :field, catalog), prob, alg, init_kwargs,
        unknown, nothing, Int[], Float64[], max_history, invariants, Dict{SymbolDescriptor, Tuple{Int, Vector{Float64}}}(),
        Dict{SymbolDescriptor, Tuple{Int, Vector{Vector{Float64}}}}()
    )
    record!(a)
    a.stats_baseline = _copy_stats(_integ_stats(integ))
    return a
end

# Adapter of a fork: same model and settings, its own integrator and history.
function _fork_adapter(a::IntegratorAdapter, integ, init_kwargs, storage::RunStorage)
    f = IntegratorAdapter(integ; a.prob, a.alg, init_kwargs, a.max_history, a.invariants, a.catalog, storage)
    append!(f.repeated, filter(t -> !_is_before(integ, Float64(integ.t), t), a.repeated))     # it starts from what they led to
    return f
end

# One step of the solver, with what the run keeps in its task. Returns whether an event was found again in it.
function _advance!(a::IntegratorAdapter)
    t, before = a.integ.t, _last_event(a.integ)
    isempty(a.storage) ? solver_call(advance!, a.integ) : with_storage(() -> solver_call(advance!, a.integ), a.storage)
    now = _last_event(a.integ)
    here = _same_moment(t, a.integ.t)
    here || empty!(a.events_now)
    now == 0 && return false
    here && isempty(a.events_now) && before != 0 && push!(a.events_now, before)
    again = now in a.events_now
    again || push!(a.events_now, now)
    (again && !any(s -> _same_moment(s, a.integ.t), a.repeated)) || return false
    push!(a.repeated, Float64(a.integ.t))
    return true
end

"""
    record!(adapter)

Append the integrator's current `(t, u, p)` to the history (a second record at the same time
replaces the first). A callback may have changed `p` during the step, so it is compared every time.
"""
function record!(a::IntegratorAdapter)
    integ = a.integ
    _same_p(integ.p, a.p_snapshot) || (a.p_snapshot = _snapshot_p(integ.p))
    t = Float64(integ.t)
    seen, a.nreject = a.nreject, _stat(_integ_stats(integ), :nreject)
    if !isempty(a.ts) && a.ts[end] == t
        a.us[end] = _copy_state(integ.u)
        a.ps[end] = a.p_snapshot
    else
        u = _copy_state(integ.u)
        # a run that begins again has its first frame; one that is rewound to a dropped frame still began before
        isempty(a.ts) && a.start !== nothing && !_is_before(integ, a.start.t, t) && (a.start = nothing)
        push!(a.steps, isempty(a.ts) ? NO_STEP : _step_curve(a, t, u))
        # `reinit!` keeps the count and a new integrator starts at 0: the first frame only takes it over
        push!(a.rejected, isempty(a.ts) ? 0 : max(a.nreject - seen, 0))
        push!(a.ts, t)
        push!(a.us, u)
        push!(a.ps, a.p_snapshot)
    end
    if length(a.ts) > a.max_history
        drop = length(a.ts) - a.max_history
        a.start === nothing && (a.start = start_frame(a))
        foreach(v -> deleteat!(v, 1:drop), (a.ts, a.us, a.ps, a.steps, a.rejected))
        a.steps[1] = NO_STEP
        a.rejected[1] = 0
        # what is already evaluated stays valid: only its front goes, so a full history stays cheap
        foreach(c -> deleteat!(c[2], 1:min(drop, length(c[2]))), values(a.series_cache))
        for (_, vals) in values(a.step_cache)
            deleteat!(vals, 1:min(drop, length(vals)))
            isempty(vals) || (vals[1] = Float64[])
        end
        a.trimmed = a.ts[1]
    end
    return a
end

"""
    truncate_history!(adapter, n)

Keep the first `n` recorded frames (`n = 0` drops all; record a new one before reading).
"""
function truncate_history!(a::IntegratorAdapter, n::Integer)
    n = clamp(n, 0, length(a.ts))
    foreach(v -> resize!(v, n), (a.ts, a.us, a.ps, a.steps, a.rejected))
    n == 0 && (a.trimmed = nothing)
    empty!(a.events_now)
    n == 0 ? empty!(a.repeated) : filter!(t -> !_is_before(a.integ, a.ts[end], t), a.repeated)
    a.epoch += 1
    return a
end

# The step from the last frame to `(t, u)`. A callback at its end changes the state without motion; the
# state before it is the one the solver saved there, or else the end of the interpolant.
function _step_curve(a::IntegratorAdapter, t::Float64, u)
    t0, u0, p = a.ts[end], a.us[end], a.ps[end]
    _piecewise_constant(nothing, a.prob) && return StepCurve([t0, t], Any[u0, u0], p)
    before = _saved_before(a.integ, t, u)
    us = _interpolated_step(a, t0, t)
    if us === nothing || !(before === nothing || _same_state(us[end], before))
        # no interpolant, or one through the state after the callback: only the ends are known
        return StepCurve([t0, t], Any[u0, something(before, Some(u))], p)
    end
    before === nothing && _same_state(us[end], u) && (us[end] = u)
    return StepCurve(collect(range(t0, t; length = length(us))), us, p)
end

function _saved_before(integ, t::Float64, u)
    sol = _integ_sol(integ)
    (sol !== nothing && hasproperty(sol, :t) && length(sol.t) >= 2 && sol.t[end - 1] == sol.t[end] == t) || return nothing
    v = sol.u[end - 1]
    return size(v) == size(u) && !_same_state(v, u) ? v : nothing
end

# States along the last step, or `nothing` where the integrator has nothing better than its two ends:
# stochastic runs, fields (a state per point would be too large) and solvers without interpolation.
function _interpolated_step(a::IntegratorAdapter, t0::Float64, t::Float64)
    integ = a.integ
    (a.field || a.prob isa Union{SciMLBase.AbstractRODEProblem, SciMLBase.AbstractSDDEProblem} || !hasproperty(integ, :tprev)) && return nothing
    abs(Float64(integ.tprev) - t0) <= 1.0e-6 * abs(t - t0) || return nothing
    _can_interpolate(integ) || return nothing
    return try
        us = Any[_copy_state(integ(s)) for s in range(integ.tprev, integ.t; length = STEP_POINTS + 1)]
        all(v -> size(v) == size(integ.u), us) ? us : nothing
    catch e
        e isa InterruptException && rethrow()
        nothing
    end
end

_same_value(x, y) = x == y || abs(x - y) <= 1.0e-6 * max(abs(x), abs(y))
# `maximum(abs, v; init)` does not exist for static arrays
_largest(v) = isempty(v) ? 0.0 : maximum(abs, v)
function _same_state(u, v)
    size(u) == size(v) || return false
    tiny = 1.0e-12 * _largest(v)
    return all(((x, y),) -> _same_value(x, y) || abs(x - y) <= tiny, zip(u, v))
end

frame_count(a::IntegratorAdapter) = length(a.ts)
run_times(a::IntegratorAdapter) = a.ts
inspectable_symbols(a::IntegratorAdapter) = a.catalog
problem_of(a::IntegratorAdapter) = a.prob
state_at(a::IntegratorAdapter, i::Integer) = a.us[i]
start_frame(a::IntegratorAdapter) = something(a.start, (; t = a.ts[1], u = a.us[1], p = a.ps[1]))
parameters_of(a::IntegratorAdapter) = a.integ.p
parameters_at(a::IntegratorAdapter, i::Integer) = a.ps[i]
index_provider(a::IntegratorAdapter) = a.integ
is_field(a::IntegratorAdapter) = a.field

evaluate_symbol(a::IntegratorAdapter, d::SymbolDescriptor, i::Integer; entity = nothing) =
    value_from_snapshot(a.integ, d, a.us[i], a.ps[i], a.ts[i])

function start_value(a::IntegratorAdapter, d::SymbolDescriptor)
    s = start_frame(a)
    return value_from_snapshot(a.integ, d, s.u, s.p, s.t)
end

# Computed incrementally: only frames appended since the last call are evaluated (plus the last
# cached frame, which `record!` may overwrite). A changed `epoch` (rewind, trimming) invalidates
# the cache.
function symbol_series(a::IntegratorAdapter, d::SymbolDescriptor)
    _forget_expressions!(a.series_cache, d)
    n = length(a.ts)
    epoch, ys = get(a.series_cache, d, (a.epoch, Float64[]))
    (epoch != a.epoch || length(ys) > n) && (ys = Float64[])
    for i in max(1, length(ys)):n
        v = _scalar_float(evaluate_scalar(a, d, i))
        i <= length(ys) ? (ys[i] = v) : push!(ys, v)
    end
    a.series_cache[d] = (a.epoch, ys)
    return ys
end

_snapshot_scalar(target, d::SymbolDescriptor, u, p, t) = d.kind === :expr ?
    eval_compiled(d.key::CompiledExpr, q -> value_from_snapshot(target, q, u, p, t)) : value_from_snapshot(target, d, u, p, t)

const MAX_KEPT_EXPRESSIONS = 12

# Expressions come and go with what is typed: only so many are kept along the run.
function _forget_expressions!(cache::Dict, d::SymbolDescriptor)
    d.kind === :expr && !haskey(cache, d) && count(q -> q.kind === :expr, keys(cache)) >= MAX_KEPT_EXPRESSIONS &&
        filter!(((q, _),) -> q.kind !== :expr, cache)
    return nothing
end

# Values of a symbol along every step, evaluated once per step.
function _step_series(a::IntegratorAdapter, d::SymbolDescriptor)
    _forget_expressions!(a.step_cache, d)
    epoch, vals = get(a.step_cache, d, (a.epoch, Vector{Float64}[]))
    (epoch != a.epoch || length(vals) > length(a.steps)) && (vals = Vector{Float64}[])
    for i in (length(vals) + 1):length(a.steps)
        s = a.steps[i]
        push!(vals, Float64[_scalar_float(_snapshot_scalar(a.integ, d, u, s.p, t)) for (t, u) in zip(s.ts, s.us)])
    end
    a.step_cache[d] = (a.epoch, vals)
    return vals
end

function dense_columns(a::IntegratorAdapter, descs)
    all(d -> d.kind in (:independent, :state, :observed, :derived, :parameter, :expr), descs) || return nothing
    any(d -> d.kind === :expr, descs) || return _join_steps(a, [_step_series(a, d) for d in descs], [symbol_series(a, d) for d in descs])
    return try
        steps, frames = [_step_series(a, d) for d in descs], [symbol_series(a, d) for d in descs]
        # an expression that is not a number everywhere is not drawn
        any(d -> d.kind === :expr && !(evaluate_scalar(a, d, 1) isa Real), descs) ? nothing : _join_steps(a, steps, frames)
    catch e
        e isa SafeExprError || rethrow()
        nothing
    end
end

# Columns along all steps, in one curve with a NaN row (listed in `gaps`) wherever the state was changed
# between two steps. `vals[j][i]` are the values of column j along step i, `frames[j]` those at the frames.
function _join_steps(a::IntegratorAdapter, vals::Vector{Vector{Vector{Float64}}}, frames::Vector{Vector{Float64}})
    n, m, steps = frame_count(a), length(vals), a.steps
    # every 1st, 2nd, 4th or 8th point, always with both ends
    skip = STEP_POINTS ÷ prevpow(2, clamp(cld(CURVE_POINTS, max(n - 1, 1)), 1, STEP_POINTS))
    most = sum(s -> length(s.ts), steps; init = 0) + n + 1
    g = (; t = Vector{Float64}(undef, most), seg = Vector{Int}(undef, most), frac = Vector{Float64}(undef, most), cols = [Vector{Float64}(undef, most) for _ in 1:m], gaps = Int[])
    # jump processes hold their value and then jump: those stay connected
    connected = _piecewise_constant(nothing, a.prob)
    r = 0                                                  # rows written
    for i in 2:n
        ts = steps[i].ts
        joined = r > 0 && all(q -> _continues(g.cols[q], r, vals[q][i][1]), 1:m)
        r == 0 || joined || connected || (r = _gap_row!(g, r, ts[1], i - 1))
        r = _step_rows!(g, r, ts, i - 1, vals, i, joined, length(ts) > 2 ? skip : 1)
    end
    if n >= 1 && !(r > 0 && all(q -> _continues(g.cols[q], r, frames[q][n]), 1:m))
        r == 0 || connected || (r = _gap_row!(g, r, a.ts[n], n))
        r += 1
        g.t[r], g.seg[r], g.frac[r] = a.ts[n], n, 0.0
        foreach(q -> g.cols[q][r] = frames[q][n], 1:m)
    end
    foreach(v -> resize!(v, r), (g.t, g.seg, g.frac))
    foreach(v -> resize!(v, r), g.cols)
    return g
end

_continues(col::Vector{Float64}, r::Int, v::Float64) = _same_value(col[r], v) || (isnan(col[r]) && isnan(v))

function _gap_row!(g, r::Int, t::Float64, i::Int)
    r += 1
    g.t[r], g.seg[r], g.frac[r] = t, max(i - 1, 1), 0.0
    foreach(c -> c[r] = NaN, g.cols)
    push!(g.gaps, r)
    return r
end

function _step_rows!(g, r::Int, ts::Vector{Float64}, seg::Int, vals, i::Int, joined::Bool, skip::Int)
    t0, dt = ts[1], ts[end] - ts[1]
    ks = (joined ? 1 + skip : 1):skip:length(ts)
    for (j, k) in enumerate(ks)
        g.t[r + j], g.seg[r + j], g.frac[r + j] = ts[k], seg, (ts[k] - t0) / dt
    end
    for (q, col) in enumerate(g.cols)
        v = vals[q][i]
        for (j, k) in enumerate(ks)
            col[r + j] = v[k]
        end
    end
    return r + length(ks)
end

stats_of(a::IntegratorAdapter) = _integ_stats(a.integ)
retcode_of(a::IntegratorAdapter) = integ_retcode(a.integ)
algorithm_of(a::IntegratorAdapter) = a.alg

# How the clock finds a frame between two recorded ones. Drawing uses the curves of the steps instead.
interpolation_kind(a::IntegratorAdapter) = _piecewise_constant(nothing, a.prob) ? :previous : :linear

function frame_at(a::IntegratorAdapter, c::TimeCursor)
    c.follow_live && return frame_count(a)
    return _frame_at(a, time_domain(a), c)
end
