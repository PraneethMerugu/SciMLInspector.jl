# Step size plot: frame and recipe.

struct StepFrame <: PlotFrame
    line::Vector{Makie.Point2f}
    color::Makie.RGBAf
    others::Vector{Makie.Point2f}             # other runs, separated by NaN points
    others_color::Vector{Makie.RGBAf}
    rejected::Vector{Makie.Point2f}           # steps that took more than one attempt
    events::Vector{Float32}
    note::String                              # why there is no curve
end
const STEP_CURVE_POINTS = 2000

# Steps as columns. Of a long run every interval keeps its smallest and largest step, because single small steps are what
# one looks for.
function _step_curve(s::StepSizes)
    n = length(s.t)
    n <= STEP_CURVE_POINTS && return s.t, s.dt
    keep = Int[]
    for r in Iterators.partition(1:n, cld(2n, STEP_CURVE_POINTS))
        lo, hi = r[argmin(view(s.dt, r))], r[argmax(view(s.dt, r))]
        append!(keep, lo == hi ? (lo,) : minmax(lo, hi))
    end
    return s.t[keep], s.dt[keep]
end

# `others` are `adapter => color`.
function step_frame(a::AbstractRunAdapter; color = NO_COLOR, others = ())
    s = step_sizes(a)
    t, dt = _step_curve(s)
    points(ts, ys) = isempty(ts) ? copy(_NAN_LINE) : Makie.Point2f[Makie.Point2f(_f32(x), _f32(y)) for (x, y) in zip(ts, ys)]
    again = s.rejected_in === nothing ? Int[] : findall(>(0), s.rejected_in)
    rest = joined_curves(b -> (_step_curve(step_sizes(b)),), Makie.Point2f, [o for o in others if step_sizes(first(o)).known.ok && !isempty(step_sizes(first(o)).t)])
    note = s.known.ok ? (isempty(t) ? "no steps yet" : "") : s.known.reason
    return StepFrame(points(t, dt), color, rest..., points(s.t[again], s.dt[again]), Float32.(s.events), note)
end

"""
    LogNumbers()

Ticks of a logarithmic axis as plain numbers. Makie's own are powers of ten, such as 10^-0.6 on a short axis.
"""
struct LogNumbers end
function Makie.get_ticks(::LogNumbers, _, _, lo::Real, hi::Real)
    (isfinite(lo) && isfinite(hi) && 0 < lo < hi) || return Float64[], String[]
    decades = floor(Int, log10(lo)):ceil(Int, log10(hi))
    within(xs) = filter(x -> lo <= x <= hi, xs)
    vals = length(decades) > 7 ? within([10.0^k for k in decades if k % cld(length(decades), 6) == 0]) :
        length(decades) > 3 ? within([10.0^k for k in decades]) : within([m * 10.0^k for k in decades for m in (1, 2, 5)])
    length(vals) < 3 && (vals = within(Makie.get_tickvalues(Makie.WilkinsonTicks(5; k_min = 3), lo, hi)))
    return vals, [_fmt(v) for v in vals]
end

"""
    stepsizeplot(solution; at = nothing)
    stepsizeplot!(axis, solution; ...)

The size of every step the solver took, against time: where a problem is stiff or changes fast the steps are small. Use
an axis with `yscale = log10`. Thin lines mark events. A solution knows its steps only if it saved all of them
(no `saveat`); otherwise the plot is empty. `at` is a time to mark. Works with every Makie backend.
"""
Makie.@recipe StepSizePlot (steps::StepFrame, cursor::Vector{Float32}) begin
    "Color of the curve, unless several runs are compared."
    linecolor = Makie.wong_colors()[1]
    linewidth = 1.6
    markersize = 5
    rejectedcolor = :red
    eventcolor = (:gray, 0.6)
    atcolor = :orange
    visible = true
end

function Makie.plot!(p::StepSizePlot)
    map!((f, v) -> (f.others, f.others_color, v && !_is_empty(f.others)), p, [:steps, :visible], [:rest_line, :rest_color, :rest_on])
    map!((f, c, v) -> (f.line, f.color == NO_COLOR ? Makie.to_color(c) : f.color, v && !_is_empty(f.line)), p, [:steps, :linecolor, :visible], [:own_line, :own_color, :own_on])
    map!((f, v) -> (f.rejected, v && !_is_empty(f.rejected)), p, [:steps, :visible], [:rejected_at, :rejected_on])
    map!((f, v) -> (isempty(f.events) ? Float32[NaN32] : f.events, v && !isempty(f.events)), p, [:steps, :visible], [:event_at, :event_on])
    map!((t, v) -> v && !isempty(t), p, [:cursor, :visible], :cursor_on)
    Makie.vlines!(p, p.event_at; color = p.eventcolor, linewidth = 1, visible = p.event_on)
    Makie.lines!(p, p.rest_line; color = p.rest_color, linewidth = p.linewidth, visible = p.rest_on)
    Makie.lines!(p, p.own_line; color = p.own_color, linewidth = p.linewidth, visible = p.own_on)
    Makie.scatter!(p, p.own_line; color = p.own_color, markersize = p.markersize, visible = p.own_on)
    Makie.scatter!(p, p.rejected_at; color = p.rejectedcolor, markersize = 8, marker = :xcross, visible = p.rejected_on)
    Makie.vlines!(p, p.cursor; color = p.atcolor, linestyle = :dash, linewidth = 1.5, visible = p.cursor_on)
    return p
end

# lines across the axis have no say in the limits
_steps_box(box, p::StepSizePlot) = _shown_box(box, filter(q -> q isa Union{Makie.Lines, Makie.Scatter}, p.plots))
Makie.data_limits(p::StepSizePlot) = _steps_box(Makie.data_limits, p)
Makie.boundingbox(p::StepSizePlot, space::Symbol = :data) = _steps_box(q -> Makie.boundingbox(q, space), p)
Makie.preferred_axis_type(::Type{<:StepSizePlot}, ::StepFrame, ::Vector{Float32}) = Makie.Axis

Makie.used_attributes(::Type{<:StepSizePlot}, ::Timeseries) = (:at,)
Makie.convert_arguments(::Type{<:StepSizePlot}, sol::Timeseries; at = nothing) =
    (step_frame(SolutionAdapter(sol)), at === nothing ? Float32[] : Float32[_f32(at)])
