# Step sizes of the solver against time.

"""
    StepSizeCanvas(spec::StepSizeSpec)

The solver's accepted steps (`step_sizes`) on a logarithmic axis, with events and, for live runs, the steps that
took several attempts. Where the steps are not known the axis says why. A click moves the clock.
"""
mutable struct StepSizeCanvas <: AbstractDomainCanvas
    const spec::StepSizeSpec
    ax::Union{Nothing, Makie.Axis}
    box::Observable{RenderFrameBox{StepFrame}}
    plot::Any                                 # the `stepsizeplot!`
end
StepSizeCanvas(spec::StepSizeSpec) =
    StepSizeCanvas(spec, nothing, Observable(RenderFrameBox(StepFrame(copy(_NAN_LINE), NO_COLOR, copy(_NAN_LINE), [NO_COLOR], copy(_NAN_LINE), Float32[], ""), 0)), nothing)

make_canvas(spec::StepSizeSpec, ::AbstractRunAdapter) = StepSizeCanvas(spec)
canvas_spec(c::StepSizeCanvas, ::PlotState) = c.spec
canvas_axes(c::StepSizeCanvas) = c.ax === nothing ? Any[] : Any[c.ax]
accepts_overlays(::StepSizeCanvas) = true
accepts_selection(::StepSizeCanvas, sel) = false
available_encodings(::StepSizeCanvas, ::AbstractRunAdapter) = EncodingSpec[EncodingSpec(:none, "None")]
apply_encoding!(::StepSizeCanvas, ::PlotState, ::EncodingSpec) = nothing
pick_at(::StepSizeCanvas, ::PlotState, pos) = NoSelection()
click_time(::StepSizeCanvas, ps::PlotState, pos) = Float64(pos[1])

function compute_step_frame(ps::PlotState)
    st = ps.session
    color = isempty(compared_items(ps)) ? NO_COLOR : run_color(ps, active_item(st))
    return step_frame(st.adapter; color, others = [run_adapter(it) => run_color(ps, it) for it in overlay_items(ps)])
end

function refresh!(c::StepSizeCanvas, ps::PlotState)
    c.ax === nothing && return nothing
    c.box[] = RenderFrameBox(compute_step_frame(ps), c.box[].version + 1)
    Makie.reset_limits!(c.ax)
    return nothing
end

_step_colors(t::InspectorTheme) = (;
    linecolor = series_color(t, 1), rejectedcolor = makie_color(t.danger), eventcolor = makie_color(t.muted, 0.6), atcolor = makie_color(t.warn),
)

function mount_canvas!(c::StepSizeCanvas, slot, ps::PlotState)
    t = ps.session.theme[]
    f = compute_step_frame(ps)
    c.box.val = RenderFrameBox(f, 1)
    ax = c.ax = Makie.Axis(slot; xlabel = time_label(ps.session.adapter), ylabel = "step size", yscale = log10, yticks = LogNumbers(), title = length(ps.session.plots) > 1 ? "" : "Step size", subtitle = f.note)
    style_axis!(ax, t)          # first: compiling the plot takes a moment, and the page shows the axis meanwhile
    c.plot = stepsizeplot!(ax, f, [_cursor_x(ps)]; _step_colors(t)...)
    track!(ps, on(b -> (push_plot!(c.plot, b.data, [_cursor_x(ps)]); ax.subtitle[] = b.data.note; nothing), c.box))
    foreach(o -> track!(ps, on(_ -> refresh!(c, ps), o)), (ps.session.data_version, ps.links))
    track!(ps, on(_ -> (Makie.update!(c.plot; arg2 = [_cursor_x(ps)]); nothing), ps.cursor))
    track!(
        ps, on(ps.session.theme) do th
            style_axis!(ax, th)
            c.box.val = RenderFrameBox(compute_step_frame(ps), c.box[].version + 1)      # the colors of the runs are of the theme
            push_plot!(c.plot, c.box[].data, [_cursor_x(ps)]; _step_colors(th)...)
        end
    )
    wire_axis_clicks!(pos -> handle_click!(ps, pos), ax, ps)
    return c
end
