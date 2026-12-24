"""
    DistributionCanvas(spec::DistributionSpec)

The metric of every member by condition, spread sideways, with the condition mean ± std. A click selects
the nearest member.
"""
mutable struct DistributionCanvas <: AbstractMetricCanvas
    const spec::DistributionSpec
    const fig::EnsembleBlocks
    metric::Union{Nothing, Metric}
    points::Vector{NTuple{2, Float64}}
end
DistributionCanvas(spec::DistributionSpec) = DistributionCanvas(spec, EnsembleBlocks(), nothing, NTuple{2, Float64}[])

make_canvas(spec::DistributionSpec, ::EnsembleAdapter) = DistributionCanvas(spec)
canvas_spec(c::DistributionCanvas, ::PlotState) = DistributionSpec(; metric = metric_name(c.metric), c.metric.reduce)

function _condition_ticks(a::EnsembleAdapter)
    K = length(a.conditions)
    step = max(1, cld(K, 8))
    idx = collect(1:step:K)
    labels = String[]
    for k in idx
        l = a.conditions[k].label
        push!(labels, length(l) > 22 ? first(l, 21) * "…" : l)
    end
    return (idx, labels)
end

function build!(c::DistributionCanvas, ps::PlotState)
    t, f = ps.session.theme[], c.fig
    ticks = _condition_ticks(ps.session.adapter)
    f.xticks[] = ticks
    # rotated labels hang down-left from their tick so neighbours never overlap
    rotate = length(ticks[1]) > 4 || any(l -> length(l) > 10, ticks[2])
    ax = Makie.Axis(
        f.grid[][1, 1]; title = "Distribution", xticks = f.xticks, xlabel = "condition",
        xticklabelrotation = rotate ? π / 4 : 0.0, xticklabelalign = rotate ? (:right, :center) : (:center, :top)
    )
    push!(f.blocks, ax)
    f.plots[:members] = Makie.scatter!(ax, copy(_NAN_LINE); color = [Makie.RGBAf(0, 0, 0, 0)], markersize = 9)
    f.plots[:failed] = Makie.scatter!(ax, copy(_NAN_LINE); marker = :xcross, markersize = 12, color = makie_color(t.danger))
    f.plots[:err] = Makie.rangebars!(ax, [NaN32], [NaN32], [NaN32]; color = makie_color(t.plot_fg), whiskerwidth = 10, linewidth = 1.5)
    f.plots[:means] = Makie.scatter!(ax, copy(_NAN_LINE); marker = :diamond, markersize = 16, color = makie_color(t.warn), strokecolor = makie_color(t.plot_fg), strokewidth = 1.2)
    _ring_plots!(c, ax, t)
    wire_axis_clicks!(pos -> handle_click!(ps, pos), ax, ps)
    return nothing
end

function update!(c::DistributionCanvas, ps::PlotState)
    a, plots = ps.session.adapter::EnsembleAdapter, c.fig.plots
    ax = c.fig.blocks[1]
    metric = metric_values(c.metric, ps)
    n = member_count(a)
    xs = Vector{Float64}(undef, n)
    for cg in a.conditions
        m = length(cg.members)
        for (q, k) in enumerate(cg.members)
            # deterministic spread in [-0.28, 0.28] around the condition index
            xs[k] = cg.id + (m == 1 ? 0.0 : 0.56 * ((q - 1) / (m - 1) - 0.5))
        end
    end
    ok = a.ok
    ylim = _ok_limits(metric[ok])
    # failed members far off the successful range are pinned to the axis edge
    shown = ylim === nothing ? metric : [ok[k] || !isfinite(metric[k]) ? metric[k] : clamp(metric[k], ylim...) for k in 1:n]
    colors = Makie.RGBAf[length(a.conditions) in 2:COLORED_CONDITIONS ? _condition_color(a, a.member_condition[k], ps.session.theme[]) : series_color(ps.session.theme[], 1) for k in 1:n if ok[k]]
    push_plot!(plots[:members], _nonempty(_pts(xs[ok], metric[ok])); color = isempty(colors) ? [Makie.RGBAf(0, 0, 0, 0)] : colors)
    push_plot!(plots[:failed], _nonempty(_pts(xs[.!ok], shown[.!ok])))
    cx, mu, lo, hi = Float32[], Float32[], Float32[], Float32[]
    for cg in a.conditions
        vals = [metric[k] for k in cg.members if ok[k] && !isnan(metric[k])]
        length(vals) >= 2 || continue          # no replicate spread to summarize
        m = _nanmean(vals)
        isfinite(m) || continue
        s = _nanstd(vals)
        push!(cx, cg.id)
        push!(mu, m)
        push!(lo, m - s)
        push!(hi, m + s)
    end
    if isempty(cx)
        push_plot!(plots[:err], [NaN32], [NaN32], [NaN32])
        push_plot!(plots[:means], [Makie.Point2f(NaN32, NaN32)])
    else
        push_plot!(plots[:err], cx, lo, hi)
        push_plot!(plots[:means], Makie.Point2f.(cx, mu))
    end
    _push_rings!(c, ps, xs, shown)
    c.points = collect(zip(xs, shown))
    ax.ylabel[] = _metric_label(c.metric, ps)
    ax.title[] = (isempty(cx) ? "One member per condition: no mean ± std" :
        "Diamonds: condition mean ± std") *
        _metric_notes(a, metric, c.metric) * (any(k -> !ok[k] && shown[k] != metric[k], 1:n) ? "\noff-scale failed values pinned to edge" : "")
    ax.limits[] = (nothing, ylim)
    Makie.reset_limits!(ax)
    return nothing
end

pick_at(c::DistributionCanvas, ps::PlotState, pos) = _nearest_member(c, ps, pos)
