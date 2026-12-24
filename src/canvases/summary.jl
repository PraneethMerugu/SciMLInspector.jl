# Bar chart of scalar metrics for `SummaryRunAdapter` (fills the whole figure).

struct SummaryFrame
    xs::Vector{Float32}
    ys::Vector{Float32}
    ylabel::String
end

"""
    SummaryCanvas(spec::SummarySpec)

Bar chart of the named scalar metrics of a [`SummaryRunAdapter`](@ref), with `value` and
`log10 |value|` encodings. Clicking a bar shows the exact value.
"""
mutable struct SummaryCanvas <: AbstractDomainCanvas
    const spec::SummarySpec
    ax::Any
    plot::Any
    box::Observable{RenderFrameBox{SummaryFrame}}
    xticks::Observable{Any}
end

SummaryCanvas(spec::SummarySpec) = SummaryCanvas(spec, nothing, nothing, Observable(RenderFrameBox(SummaryFrame(Float32[1], Float32[0], ""), 0)), Observable{Any}(Makie.automatic))

make_canvas(spec::SummarySpec, ::AbstractRunAdapter) = SummaryCanvas(spec)
canvas_spec(::SummaryCanvas, ps::PlotState) = SummarySpec(; encoding = ps.encoding[].id)
accepts_selection(::SummaryCanvas, sel) = sel isa MetricSelection
uses_cursor(::SummaryCanvas) = false
canvas_axes(c::SummaryCanvas) = c.ax === nothing ? Any[] : Any[c.ax]

available_encodings(::SummaryCanvas, ::AbstractRunAdapter) = EncodingSpec[EncodingSpec(:value, "Value"), EncodingSpec(:log10, "log10 |value|")]

function compute_summary_frame(ps::PlotState)
    a = ps.session.adapter
    descs = inspectable_symbols(a)
    vals = Float64[_scalar_float(evaluate_symbol(a, d, 1)) for d in descs]
    if ps.encoding[].id === :log10
        vals = [v == 0 ? NaN : log10(abs(v)) for v in vals]
    end
    return SummaryFrame(Float32.(1:length(vals)), Float32[_f32(v) for v in vals], ps.encoding[].id === :log10 ? "log10 |value|" : "value")
end

function mount_canvas!(c::SummaryCanvas, slot, ps::PlotState)
    a = ps.session.adapter
    ps.encoding.val = find_encoding(ps, c.spec.encoding)
    t = ps.session.theme[]
    descs = inspectable_symbols(a)
    c.xticks[] = (collect(1:length(descs)), [d.label for d in descs])
    title = a isa SummaryRunAdapter ? a.title : "Summary"
    ax = Makie.Axis(slot; title, xticks = c.xticks, ylabel = "value", xticklabelrotation = length(descs) > 6 ? pi / 6 : 0.0)
    c.ax = ax
    f = compute_summary_frame(ps)
    c.box.val = RenderFrameBox(f, 1)
    style_axis!(ax, t)
    c.plot = Makie.barplot!(ax, f.xs, f.ys; color = [series_color(t, k) for k in eachindex(f.xs)])
    track!(
        ps, on(c.box) do b
            push_plot!(c.plot, b.data.xs, b.data.ys)
            ax.ylabel[] = b.data.ylabel
            Makie.reset_limits!(ax)
            nothing
        end
    )
    track!(ps, on(enc -> apply_encoding!(c, ps, enc), ps.encoding))
    track!(
        ps, on(ps.session.theme) do th
            style_axis!(ax, th)
            c.plot.color[] = [series_color(th, k) for k in eachindex(c.box[].data.xs)]
            nothing
        end
    )
    wire_axis_clicks!(pos -> handle_click!(ps, pos), ax, ps)
    return c
end

function apply_encoding!(c::SummaryCanvas, ps::PlotState, ::EncodingSpec)
    c.box[] = RenderFrameBox(compute_summary_frame(ps), c.box[].version + 1)
    return nothing
end

function pick_at(::SummaryCanvas, ps::PlotState, pos)
    descs = inspectable_symbols(ps.session.adapter)
    k = round(Int, pos[1])
    return 1 <= k <= length(descs) ? MetricSelection(ps.session.active_item[], descs[k].name) : NoSelection()
end
