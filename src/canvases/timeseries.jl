# Multi-series trajectory plot with a time cursor and click-to-scrub.

"""
    TimeseriesCanvas(spec::TimeseriesSpec)

Overlay of up to $(TS_SLOTS) scalar series against [`run_times`](@ref), with a dashed time
cursor, the active SafeExpr as a derived dashed series, and the series of the selection (such as a clicked field site). With several visible items the color is the item and the line
pattern the series; the active item has the thicker lines. A click moves the clock. Encodings are
y-transforms: raw, normalized to [0, 1], or log10|y|.

A saved run with too many points to draw is thinned; zooming in draws the visible times with more of its points.
"""
mutable struct TimeseriesCanvas <: AbstractDomainCanvas
    const spec::TimeseriesSpec
    const series::Observable{Vector{SymbolDescriptor}}
    transform::Symbol
    ax::Union{Nothing, Makie.Axis}
    box::Observable{RenderFrameBox{SeriesFrame}}
    plot::Any                                              # the `timeseriesplot!`
    window::Union{Nothing, Tuple{Float64, Float64}}        # times drawn with more points after zooming in
end

function TimeseriesCanvas(spec::TimeseriesSpec)
    none() = [copy(_NAN_LINE) for _ in RUN_PATTERNS]
    empty = SeriesFrame([copy(_NAN_LINE) for _ in 1:TS_SLOTS], String[], 0, none(), NO_COLOR, none(), [[NO_COLOR] for _ in RUN_PATTERNS], copy(_NAN_LINE), copy(_NAN_LINE), "", EditMark[])
    return TimeseriesCanvas(spec, Observable(SymbolDescriptor[]), spec.encoding, nothing, Observable(RenderFrameBox(empty, 0)), nothing, nothing)
end

make_canvas(spec::TimeseriesSpec, ::AbstractRunAdapter) = TimeseriesCanvas(spec)
function canvas_spec(c::TimeseriesCanvas, ps::PlotState)
    default = c.series[] == default_series(ps.session.adapter)
    return TimeseriesSpec(; idxs = default ? nothing : _idx_of.(c.series[]), encoding = ps.encoding[].id)
end
# a site or entity is shown by its series, a state by its time
accepts_selection(::TimeseriesCanvas, sel) = !(sel isa Union{NoSelection, ItemSelection, MetricSelection})
link_availability(::SelectionAsSeries, ::TimeseriesCanvas) = available()

resolve_series(a::AbstractRunAdapter, ::Nothing) = default_series(a)
resolve_series(a::AbstractRunAdapter, idxs::Vector) = SymbolDescriptor[resolve_idx(a, i) for i in idxs]

"""
    set_series!(plot, descs)

Choose what a time plot draws.
"""
function set_series!(ps::PlotState, descs::Vector{SymbolDescriptor})
    ps.canvas.series[] = descs
    view_changed!(ps)
    return nothing
end
accepts_overlays(::TimeseriesCanvas) = true
canvas_axes(c::TimeseriesCanvas) = c.ax === nothing ? Any[] : Any[c.ax]

function available_encodings(::TimeseriesCanvas, ::AbstractRunAdapter)
    return EncodingSpec[
        EncodingSpec(:raw, "Raw values"),
        EncodingSpec(:normalized, "Normalized [0, 1]"),
        EncodingSpec(:log10, "log10 |value|"),
    ]
end

# The series of what is selected, or `nothing`.
function _selected_series(ps::PlotState)
    has_link(ps, SelectionAsSeries) || return nothing
    sel = ps.selection[]
    id = selection_item(sel)
    (id === nothing || !is_visible(ps, id)) && return nothing
    return selection_series(sel, run_adapter(find_item(ps.session, id)))
end

_cursor_x(ps::PlotState) = _f32(something(cursor_time(ps.cursor[]), 0.0))

function compute_series_frame(c::TimeseriesCanvas, ps::PlotState)
    st = ps.session
    # next to its ghost alone, a run keeps a color per quantity, and so does the ghost
    behind = overlay_items(ps)
    alone = isempty(compared_items(ps))
    others = alone ? Pair[] : [run_adapter(it) => run_color(ps, it) for it in behind]
    ghost = alone && !isempty(behind) ? run_adapter(only(behind)) => [makie_color(ghost_color(st.theme[].series[mod1(k, end)], st.theme[])) for k in 1:TS_SLOTS] : nothing
    return series_frame(st.adapter, c.series[]; c.transform, others, ghost, color = run_color(ps, active_item(st)), expr = expr_curve(st), selected = _selected_series(ps), edits = _edit_marks(ps), c.window)
end

# The times to draw finely when `x0` to `x1` are visible: more than those, so that moving and zooming a little changes nothing.
# `nothing` where the whole run is, where no curve is thinned, and for live runs, which change all the time.
function _fine_window(c::TimeseriesCanvas, ps::PlotState, x0::Float64, x1::Float64)
    runs = [ps.session.adapter; run_adapter.(overlay_items(ps))]
    all(a -> a isa SolutionAdapter, runs) && any(a -> frame_count(a) > OVERLAY_POINTS ÷ 2, runs) || return nothing
    lo, hi = extrema(Float64(t) for a in runs for t in (run_times(a)[1], run_times(a)[end]))
    (x0 < x1 && x0 < hi && x1 > lo && x1 - x0 < (hi - lo) / 2) || return nothing
    w = c.window
    w !== nothing && w[1] <= max(x0, lo) && w[2] >= min(x1, hi) && w[2] - w[1] <= 6(x1 - x0) && return w
    return 2x0 - x1, 2x1 - x0
end

function _limits_changed!(c::TimeseriesCanvas, ps::PlotState, limits)
    x0 = Float64(limits.origin[1])
    w = _fine_window(c, ps, x0, x0 + Float64(limits.widths[1]))
    w == c.window && return nothing
    c.window = w
    refresh!(c, ps; autolimits = false)
    return nothing
end

const MAX_EDIT_MARKS = 60

# Times and labels of what was changed in a run by hand: the edits it was forked with, parameter and state edits, and
# the events of plugins.
_run_edits(::AbstractItem) = Tuple{Float64, String}[]
function _run_edits(it::LiveBranchItem)
    src = it.provenance.source
    out = src isa ForkSource ? Tuple{Float64, String}[(src.t, event_label(e)) for e in src.edits] : Tuple{Float64, String}[]
    append!(out, (event_time(e), event_label(e)) for e in it.provenance.events if !(e isa Union{Reinitialized, HistoryTrimmed}))
    return out
end

# The newest edits of the runs a plot shows; those of one run at one time share a mark.
function _edit_marks(ps::PlotState)
    st, out = ps.session, EditMark[]
    items = [active_item(st); overlay_items(ps)]
    several = length(items) > 1
    for it in items
        d, edits = time_domain(run_adapter(it)), _run_edits(it)
        for t in unique(first.(edits))
            t in d || continue
            text = join((l for (s, l) in edits if s == t), ", ")
            push!(out, EditMark(_f32(t), several ? "$(item_label(it)): $text" : text, several ? run_color(ps, it) : makie_color(st.theme[].plot_fg)))
        end
    end
    sort!(out; by = m -> m.t)
    return out[max(1, end - MAX_EDIT_MARKS + 1):end]
end

function _push_series!(c::TimeseriesCanvas, ps::PlotState, f::SeriesFrame; attrs...)
    push_plot!(c.plot, f, [_cursor_x(ps)]; attrs...)
    c.ax.ylabel[] = f.ylabel
    return nothing
end

function refresh!(c::TimeseriesCanvas, ps::PlotState; autolimits::Bool = true)
    c.ax === nothing && return nothing
    c.box[] = RenderFrameBox(compute_series_frame(c, ps), c.box[].version + 1)
    autolimits && (_leave_room!(c); Makie.reset_limits!(c.ax))
    return nothing
end

# Edits are marked above the curves.
function _leave_room!(c::TimeseriesCanvas)
    margin = _marks_margin(c.box[].data.edits, c.ax.scene.viewport[].widths[2])
    margin == c.ax.yautolimitmargin[] || (c.ax.yautolimitmargin[] = margin)
    return nothing
end

_series_colors(t::InspectorTheme) = (;
    seriescolors = [series_color(t, k) for k in 1:TS_SLOTS], exprcolor = makie_color(t.accent), selectedcolor = pick_color(t), atcolor = makie_color(t.warn),
)

function mount_canvas!(c::TimeseriesCanvas, slot, ps::PlotState)
    t = ps.session.theme[]
    c.series.val = resolve_series(ps.session.adapter, c.spec.idxs)
    ps.encoding.val = find_encoding(ps, c.spec.encoding)
    f = compute_series_frame(c, ps)
    c.box.val = RenderFrameBox(f, 1)
    ax = c.ax = Makie.Axis(slot; xlabel = time_label(ps.session.adapter), ylabel = f.ylabel, title = length(ps.session.plots) > 1 ? "" : "Time series")
    style_axis!(ax, t)
    c.plot = timeseriesplot!(ax, f, [_cursor_x(ps)]; _series_colors(t)...)
    track!(ps, on(b -> _push_series!(c, ps, b.data), c.box))
    foreach(o -> track!(ps, on(_ -> refresh!(c, ps), o)), (c.series, ps.session.expr_version, ps.session.data_version, ps.selection, ps.links))
    track!(ps, on(_ -> (Makie.update!(c.plot; arg2 = [_cursor_x(ps)]); nothing), ps.cursor))
    track!(ps, on(enc -> apply_encoding!(c, ps, enc), ps.encoding))
    track!(ps, on(lims -> _limits_changed!(c, ps, lims), ax.finallimits))
    track!(
        ps, on(ps.session.theme) do th
            style_axis!(ax, th)
            c.box.val = RenderFrameBox(compute_series_frame(c, ps), c.box[].version + 1)      # the colors of the runs are of the theme
            _push_series!(c, ps, c.box[].data; _series_colors(th)...)
        end
    )
    _leave_room!(c)
    # a zoomed view stays; the new margin counts from the next Fit or step on
    track!(ps, on(_ -> (isempty(c.box[].data.edits) || _leave_room!(c); nothing), ax.scene.viewport))
    wire_axis_clicks!(pos -> handle_click!(ps, pos), ax, ps)
    return c
end

# Next to other plots a click only moves the clock, so what is selected there stays selected. As the
# only plot it also selects the state at that time.
function pick_at(c::TimeseriesCanvas, ps::PlotState, pos)
    length(ps.session.plots) > 1 && return NoSelection()
    it, cur = _snap_time(ps.session, pos[1])
    return cur isa NoCursor ? NoSelection() : StatePoint(item_id(it), cursor_time(cur))
end
click_time(::TimeseriesCanvas, ps::PlotState, pos) = Float64(pos[1])

function apply_encoding!(c::TimeseriesCanvas, ps::PlotState, enc::EncodingSpec)
    enc.id in (:raw, :normalized, :log10) || return nothing
    c.transform = enc.id
    refresh!(c, ps)
    return nothing
end
