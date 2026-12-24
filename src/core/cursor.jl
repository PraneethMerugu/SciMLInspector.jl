# Shared clock of a workspace: cursor values, the time domain of a run, and the mapping from a
# cursor to a run's own frames. Runs have different grids (forks start later, ensembles are
# resampled, stochastic steps adapt), so a cursor holds a time or step, never a frame index.

"""
    AbstractCursor

Position on the workspace clock: `NoCursor`, [`TimeCursor`](@ref) or
[`StepCursor`](@ref). This set is closed.
"""
abstract type AbstractCursor end

"""
    NoCursor()

Cursor of a workspace without a clock (scalar summaries, nonlinear solves).
"""
struct NoCursor <: AbstractCursor end

"""
    TimeCursor(t; follow_live = false)

Cursor at continuous time `t`. With `follow_live = true` the clock moves with the steered live
run, which shows its newest frame.
"""
struct TimeCursor <: AbstractCursor
    t::Float64
    follow_live::Bool
    function TimeCursor(t::Real; follow_live::Bool = false)
        isfinite(t) || throw(ArgumentError("cursor time must be finite, got $t"))
        return new(Float64(t), follow_live)
    end
end

"""
    StepCursor(k)

Cursor at integer step `k` of a discrete clock (iterations, Monte Carlo steps).
"""
struct StepCursor <: AbstractCursor
    k::Int
end

"""
    TimeDomain(clock, t0, t1, label)

The part of the clock a run covers. `clock` is `:time`, `:step` or `:none`; `t0` and `t1` are
the first and last recorded times (`t1 < t0` for a run integrated backwards).
"""
struct TimeDomain
    clock::Symbol
    t0::Float64
    t1::Float64
    label::String
    function TimeDomain(clock::Symbol, t0::Real, t1::Real, label::AbstractString)
        clock in (:time, :step, :none) || throw(ArgumentError("clock must be :time, :step or :none; got :$clock"))
        return new(clock, Float64(t0), Float64(t1), String(label))
    end
end
const NO_TIME_DOMAIN = TimeDomain(:none, 0.0, 0.0, "")

Base.in(t::Real, d::TimeDomain) = d.clock !== :none && min(d.t0, d.t1) <= t <= max(d.t0, d.t1)

"""
    time_domain(adapter) -> TimeDomain

The clock interval covered by the run. The default reads [`run_times`](@ref): integer times
are a step clock, all others a time clock.
"""
function time_domain(a::AbstractRunAdapter)
    ts = run_times(a)
    isempty(ts) && return NO_TIME_DOMAIN
    return TimeDomain(eltype(ts) <: Integer ? :step : :time, first(ts), last(ts), time_label(a))
end

"""
    interpolation_kind(adapter) -> Symbol

What the run knows between two recorded frames: `:dense` (the solver's interpolant), `:linear`,
`:previous` (piecewise constant, as in jump and discrete processes) or `:none` (no clock).
"""
interpolation_kind(::AbstractRunAdapter) = :linear

"""
    frame_at(adapter, cursor) -> Union{Nothing, Int}

The recorded frame `adapter` shows at `cursor`, or `nothing` when the run does not cover it
(outside its domain, or a cursor of the other clock). Piecewise-constant runs use the last
frame at or before the cursor; other runs the nearest frame. At a time recorded twice (before
and after an event) the later record wins.
"""
function frame_at(a::AbstractRunAdapter, c::AbstractCursor)
    d = time_domain(a)
    d.clock === :none && return frame_count(a) >= 1 ? 1 : nothing
    return _frame_at(a, d, c)
end

_frame_at(::AbstractRunAdapter, ::TimeDomain, ::NoCursor) = nothing
_frame_at(a::AbstractRunAdapter, d::TimeDomain, c::TimeCursor) =
    d.clock === :time ? _frame_for(run_times(a), d, c.t, interpolation_kind(a)) : nothing
_frame_at(a::AbstractRunAdapter, d::TimeDomain, c::StepCursor) =
    d.clock === :step ? _frame_for(run_times(a), d, c.k, :previous) : nothing

function _frame_for(ts, d::TimeDomain, t::Real, kind::Symbol)
    t in d || return nothing
    rev = d.t1 < d.t0
    i = clamp(searchsortedlast(ts, t; rev), 1, length(ts))
    (kind === :previous || i == length(ts)) && return i
    return abs(ts[i + 1] - t) < abs(t - ts[i]) ? i + 1 : i
end

"""
    cursor_time(cursor) -> Union{Nothing, Float64}

Position on the clock as a number (`nothing` for `NoCursor`).
"""
cursor_time(::NoCursor) = nothing
cursor_time(c::TimeCursor) = c.t
cursor_time(c::StepCursor) = Float64(c.k)

"""
    cursor_for(adapter, t) -> AbstractCursor

Cursor at time `t` on the run's kind of clock.
"""
function cursor_for(a::AbstractRunAdapter, t::Real)
    clock = time_domain(a).clock
    return clock === :none ? NoCursor() : clock === :step ? StepCursor(round(Int, t)) : TimeCursor(t)
end

"""
    cursor_at(adapter, frame) -> AbstractCursor

Cursor at the time of a recorded frame. [`frame_at`](@ref) maps it back to that frame, or to the
last one recorded at the same time.
"""
function cursor_at(a::AbstractRunAdapter, i::Integer)
    ts = run_times(a)
    return isempty(ts) ? NoCursor() : cursor_for(a, Float64(ts[clamp(i, 1, length(ts))]))
end

"""
    nearest_frame(adapter, cursor) -> Int

[`frame_at`](@ref), or the end of the run nearer to the cursor when the run does not cover it.
"""
function nearest_frame(a::AbstractRunAdapter, c::AbstractCursor)
    i = frame_at(a, c)
    i === nothing || return i
    n, t = frame_count(a), cursor_time(c)
    (t === nothing || n <= 1) && return 1
    d = time_domain(a)
    return abs(t - d.t0) < abs(t - d.t1) ? 1 : n
end

"""
    step_frame(adapter, cursor, direction) -> Int

The next frame with another time in `direction` (`1` or `-1`), or the current one at the end.
"""
function step_frame(a::AbstractRunAdapter, c::AbstractCursor, dir::Integer)
    i = nearest_frame(a, c)
    j = i + dir
    while 1 <= j <= frame_count(a)
        # frames recorded at the same time map to the last of them
        k = frame_at(a, cursor_at(a, j))
        k !== nothing && (k - i) * dir > 0 && return k
        j += dir
    end
    return i
end
