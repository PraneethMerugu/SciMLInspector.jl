# Time plot: frames and recipe.

const TS_SLOTS = 8
# One run has a color per variable. As soon as several runs are shown, the color is the run and the line pattern
# the variable, for the active run too.
const RUN_PATTERNS = ((:solid, "——"), (:dash, "– –"), (:dot, "· · ·"), (:dashdot, "– ·"), (:dashdotdot, "– · ·"))
run_pattern(k::Integer) = RUN_PATTERNS[mod1(k, length(RUN_PATTERNS))]

struct SeriesFrame <: PlotFrame
    lines::Vector{Vector{Makie.Point2f}}         # one entry per color; unused ones hold a NaN point, and all of them next to other runs
    labels::Vector{String}
    n::Int                                       # used entries of `lines`
    active::Vector{Vector{Makie.Point2f}}        # the active run next to others, one entry per line pattern
    active_color::Makie.RGBAf
    others::Vector{Vector{Makie.Point2f}}        # other runs, one entry per line pattern, separated by NaN points
    others_color::Vector{Vector{Makie.RGBAf}}    # one color per point
    expr_line::Vector{Makie.Point2f}
    selected::Vector{Makie.Point2f}              # series of the selected thing, if it has one
    ylabel::String
    edits::Vector{EditMark}                      # in order of time
end

const _NAN_LINE = [Makie.Point2f(NaN32, NaN32)]
_is_empty(line::Vector{Makie.Point2f}) = length(line) == 1 && isnan(line[1][1])

function _transform_y(ys::Vector{Float64}, mode::Symbol)
    mode === :raw && return ys
    if mode === :normalized
        fin = filter(isfinite, ys)
        isempty(fin) && return ys
        lo, hi = extrema(fin)
        hi > lo || return fill(0.5, length(ys))
        return (ys .- lo) ./ (hi - lo)
    elseif mode === :log10
        return [y == 0 ? NaN : log10(abs(y)) for y in ys]
    end
    throw(ArgumentError("the transform of a time plot is :raw, :normalized or :log10; got :$mode"))
end

function _points(ts::Vector{Float64}, ys::Vector{Float64}, idx::Vector{Int})
    isempty(idx) && return copy(_NAN_LINE)
    return Makie.Point2f[Makie.Point2f(_f32(ts[i]), _f32(ys[i])) for i in idx]
end
_curve_points(::Nothing, ::Symbol, window) = copy(_NAN_LINE)
_curve_points(c::NamedTuple, transform::Symbol, window) = (y = _transform_y(c.y, transform); _points(c.t, y, series_indices(c.t, y, window)))

# The quantities drawn with line pattern `q`, as curves of a run.
function _pattern_curves(a::AbstractRunAdapter, descs, transform::Symbol, q::Int)
    return map(descs[q:length(RUN_PATTERNS):min(end, TS_SLOTS)]) do d
        g = drawn_columns(a, (d,))
        (g.t, _transform_y(g.cols[1], transform))
    end
end

# `others` are `adapter => color`; with any, the run itself is drawn in `color`. Without, `ghost` is `adapter => colors`,
# another run drawn behind it with a color per quantity. `expr` and `selected` are curves
# `(; t, y, gaps)` or `nothing`; `edits` are marked at their times. Curves with too many points to draw are thinned, less so
# in the times `window`.
function series_frame(a::AbstractRunAdapter, descs; transform::Symbol = :raw, others = (), ghost = nothing, color = NO_COLOR, expr = nothing, selected = nothing, edits = EditMark[], window = nothing)
    compared = !isempty(others)
    own = compared ? SymbolDescriptor[] : descs[1:min(end, TS_SLOTS)]
    lines = [copy(_NAN_LINE) for _ in 1:TS_SLOTS]
    for (k, d) in enumerate(own)
        g = drawn_columns(a, (d,))
        lines[k] = _curve_points((; g.t, y = g.cols[1]), transform, window)
    end
    active = map(eachindex(RUN_PATTERNS)) do q
        compared || return copy(_NAN_LINE)
        pts = Makie.Point2f[]
        for (t, y) in _pattern_curves(a, descs, transform, q)
            append!(pts, _points(t, y, series_indices(t, y, window)), _NAN_LINE)
        end
        isempty(pts) ? copy(_NAN_LINE) : pts
    end
    rest = [joined_curves(b -> _pattern_curves(b, descs, transform, q), Makie.Point2f, others; window) for q in eachindex(RUN_PATTERNS)]
    if ghost !== nothing && !compared
        b, colors = ghost
        curve(k) = (g = drawn_columns(b, (descs[k],)); ((g.t, _transform_y(g.cols[1], transform)),))
        rest[1] = joined_curves(curve, Makie.Point2f, [k => colors[k] for k in eachindex(own)]; window)
    end
    ylabel = transform === :raw ? "value" : transform === :normalized ? "normalized" : "log10 |value|"
    return SeriesFrame(
        lines, String[d.label for d in descs[1:min(end, TS_SLOTS)]], length(own), active, color, first.(rest), last.(rest),
        _curve_points(expr, transform, window), _curve_points(selected, transform, window), ylabel, edits
    )
end

"""
    timeseriesplot(solution; idxs, transform = :raw, at = nothing)
    timeseriesplot!(axis, solution; ...)

Quantities of a solution against time, as [`inspect`](@ref) draws them: between the saved steps where the solution
can be interpolated.

- `idxs`: one quantity or a vector of up to $(TS_SLOTS), as in [`TimeseriesSpec`](@ref), such as `[:x, "x + y"]`.
- `transform`: `:raw`, `:normalized` (each to [0, 1]) or `:log10` (of the absolute value).
- `at`: a time to mark with a dashed line.

`axislegend()` lists the quantities. Works with every Makie backend.
"""
Makie.@recipe TimeseriesPlot (series::SeriesFrame, cursor::Vector{Float32}) begin
    "Colors of the quantities, in order."
    seriescolors = Makie.wong_colors()
    linewidth = 2.0
    "Color of an expression next to the quantities."
    exprcolor = :black
    selectedcolor = :magenta
    atcolor = :orange
    visible = true
end

function Makie.plot!(p::TimeseriesPlot)
    for q in eachindex(RUN_PATTERNS)
        pts, col, on = Symbol(:others_, q), Symbol(:others_color_, q), Symbol(:others_on_, q)
        map!((f, v) -> (f.others[q], f.others_color[q], v && !_is_empty(f.others[q])), p, [:series, :visible], [pts, col, on])
        Makie.lines!(p, getproperty(p, pts); color = getproperty(p, col), linewidth = 1.6, linestyle = first(run_pattern(q)), visible = getproperty(p, on))
    end
    for k in 1:TS_SLOTS
        pts, col, on, name = Symbol(:line_, k), Symbol(:line_color_, k), Symbol(:line_on_, k), Symbol(:line_label_, k)
        map!((f, v) -> (f.lines[k], v && k <= f.n, get(f.labels, k, "")), p, [:series, :visible], [pts, on, name])
        map!(c -> Makie.to_color(c[mod1(k, length(c))]), p, :seriescolors, col)
        Makie.lines!(p, getproperty(p, pts); color = getproperty(p, col), linewidth = p.linewidth, visible = getproperty(p, on), label = getproperty(p, name))
    end
    for q in eachindex(RUN_PATTERNS)
        pts, on = Symbol(:active_, q), Symbol(:active_on_, q)
        map!((f, v) -> (f.active[q], v && !_is_empty(f.active[q])), p, [:series, :visible], [pts, on])
        q == 1 && map!(f -> f.active_color, p, :series, :active_color)
        Makie.lines!(p, getproperty(p, pts); color = p.active_color, linewidth = 2.4, linestyle = first(run_pattern(q)), visible = getproperty(p, on))
    end
    map!((f, v) -> (f.expr_line, v && !_is_empty(f.expr_line), f.selected, v && !_is_empty(f.selected)), p, [:series, :visible], [:expr_line, :expr_on, :selected_line, :selected_on])
    Makie.lines!(p, p.expr_line; color = p.exprcolor, linewidth = 2.2, linestyle = :dash, visible = p.expr_on)
    Makie.lines!(p, p.selected_line; color = p.selectedcolor, linewidth = 2.4, visible = p.selected_on)
    map!((t, v) -> v && !isempty(t), p, [:cursor, :visible], :cursor_on)
    Makie.vlines!(p, p.cursor; color = p.atcolor, linestyle = :dash, linewidth = 1.5, visible = p.cursor_on)
    return _draw_edit_marks!(p)
end

# the line at a time is as long as the axis, so it has no say in the limits
_curves_box(box, p::TimeseriesPlot) = _shown_box(box, filter(q -> q isa Makie.Lines, p.plots))
Makie.data_limits(p::TimeseriesPlot) = _curves_box(Makie.data_limits, p)
Makie.boundingbox(p::TimeseriesPlot, space::Symbol = :data) = _curves_box(q -> Makie.boundingbox(q, space), p)
Makie.get_plots(p::TimeseriesPlot) = Makie.AbstractPlot[q for q in p.plots if q.visible[] && haskey(q, :label) && q.label[] isa String && !isempty(q.label[])]
Makie.preferred_axis_type(::Type{<:TimeseriesPlot}, ::SeriesFrame, ::Vector{Float32}) = Makie.Axis

Makie.used_attributes(::Type{<:TimeseriesPlot}, ::Timeseries) = (:idxs, :transform, :at)
function Makie.convert_arguments(::Type{<:TimeseriesPlot}, sol::Timeseries; idxs = nothing, transform::Symbol = :raw, at = nothing)
    a = SolutionAdapter(sol)
    descs = resolve_series(a, _series_idxs(idxs))
    length(descs) <= TS_SLOTS || throw(ArgumentError("a time plot shows up to $TS_SLOTS quantities; got $(length(descs))"))
    return series_frame(a, descs; transform), at === nothing ? Float32[] : Float32[_f32(at)]
end
