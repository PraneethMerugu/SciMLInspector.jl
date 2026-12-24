"""
    ParameterMapCanvas(spec::ParameterMapSpec)

Ensemble members placed by two swept quantities (or a swept quantity and the metric) and colored by the
metric; condition means are diamonds. A click selects the nearest member. The selected member and the
pinned ones carry rings.
"""
mutable struct ParameterMapCanvas <: AbstractMetricCanvas
    const spec::ParameterMapSpec
    const fig::EnsembleBlocks
    metric::Union{Nothing, Metric}
    x::Symbol
    y::Symbol
    points::Vector{NTuple{2, Float64}}    # drawn position of every member
end
ParameterMapCanvas(spec::ParameterMapSpec) = ParameterMapCanvas(spec, EnsembleBlocks(), nothing, spec.x, spec.y, NTuple{2, Float64}[])

make_canvas(spec::ParameterMapSpec, ::EnsembleAdapter) = ParameterMapCanvas(spec)
canvas_spec(c::ParameterMapCanvas, ::PlotState) = ParameterMapSpec(; c.x, c.y, metric = metric_name(c.metric), c.metric.reduce)

"""
    map_axis_options(adapter) -> Vector{Tuple{Symbol, String}}

What a parameter map can show on its axes: the swept quantities, the member number and the metric.
"""
map_axis_options(a::EnsembleAdapter) =
    Tuple{Symbol, String}[(:auto, "auto"); (:member, "member #"); [(ax.name, ax.label) for ax in a.axes]; (:metric, "metric")]

function _check_axis(a::EnsembleAdapter, key::Symbol)
    any(o -> o[1] === key, map_axis_options(a)) && return key
    throw(ArgumentError("unknown axis `$key`; available: $(join(first.(map_axis_options(a)), ", "))"))
end

function setup!(c::ParameterMapCanvas, ps::PlotState)
    foreach(k -> _check_axis(ps.session.adapter, k), (c.x, c.y))
    return invoke(setup!, Tuple{AbstractMetricCanvas, PlotState}, c, ps)
end

function set_own_option!(c::ParameterMapCanvas, ps::PlotState; x::Symbol = c.x, y::Symbol = c.y)
    a = ps.session.adapter
    _check_axis(a, x), _check_axis(a, y)
    c.x, c.y = x, y
    return nothing
end

function _axis_keys(c::ParameterMapCanvas, a::EnsembleAdapter)
    n = length(a.axes)
    x = c.x === :auto ? (n >= 1 ? a.axes[1].name : :member) : c.x
    y = c.y === :auto ? (n >= 2 ? a.axes[2].name : :metric) : c.y
    return x, y
end

function _axis_values(c::ParameterMapCanvas, ps::PlotState, key::Symbol, metric::Vector{Float64})
    a = ps.session.adapter::EnsembleAdapter
    key === :member && return Float64.(1:member_count(a)), "member #"
    i = findfirst(ax -> ax.name === key, a.axes)
    i === nothing || return a.axes[i].values, a.axes[i].label
    return metric, _metric_label(c.metric, ps)
end

function build!(c::ParameterMapCanvas, ps::PlotState)
    t, f = ps.session.theme[], c.fig
    ax = Makie.Axis(f.grid[][1, 1]; title = "Parameter map", xautolimitmargin = (0.08, 0.08), yautolimitmargin = (0.1, 0.1))
    cb = Makie.Colorbar(f.grid[][1, 2]; colormap = f.cb_colormap, limits = f.cb_limits, ticks = f.cb_ticks, label = f.cb_label, width = 12)
    Makie.colgap!(f.grid[], 28)
    push!(f.blocks, ax, cb)
    # contrasting stroke keeps low-end viridis markers visible on the dark background
    f.plots[:members] = Makie.scatter!(ax, copy(_NAN_LINE); color = [NaN32], colormap = :viridis, colorrange = (0.0f0, 1.0f0), markersize = 12, strokewidth = 1, strokecolor = (makie_color(t.plot_fg), 0.8))
    f.plots[:failed] = Makie.scatter!(ax, copy(_NAN_LINE); marker = :xcross, markersize = 12, color = makie_color(t.danger))
    f.plots[:means] = Makie.scatter!(ax, copy(_NAN_LINE); marker = :diamond, markersize = 18, color = [NaN32], colormap = :viridis, colorrange = (0.0f0, 1.0f0), strokecolor = makie_color(t.plot_fg), strokewidth = 1.5)
    _ring_plots!(c, ax, t)
    wire_axis_clicks!(pos -> handle_click!(ps, pos), ax, ps)
    return nothing
end

function update!(c::ParameterMapCanvas, ps::PlotState)
    a, f = ps.session.adapter::EnsembleAdapter, c.fig
    ax = f.blocks[1]
    metric = metric_values(c.metric, ps)
    xk, yk = _axis_keys(c, a)
    xs0, xl = _axis_values(c, ps, xk, metric)
    ys0, yl = _axis_values(c, ps, yk, metric)
    xs, ys = copy(xs0), copy(ys0)
    swept(key) = any(ax -> ax.name === key, a.axes)
    spread = _spread_ties!(xs, ys; along = (swept(xk), swept(yk)))
    ok = a.ok
    lims = _finite_extrema(metric[ok])
    push_plot!(f.plots[:members], _nonempty(_pts(xs[ok], ys[ok])); color = any(ok) ? Float32[_f32(v) for v in metric[ok]] : [NaN32], colorrange = lims)
    push_plot!(f.plots[:failed], _nonempty(_pts(xs[.!ok], ys[.!ok])))
    # condition means (successful members only)
    mpts, mcol = Makie.Point2f[], Float32[]
    for cg in a.conditions
        mem = [k for k in cg.members if ok[k]]
        length(mem) > 1 || continue
        push!(mpts, Makie.Point2f(_f32(_nanmean(xs0[mem])), _f32(_nanmean(ys0[mem]))))
        push!(mcol, _f32(_nanmean(metric[mem])))
    end
    push_plot!(f.plots[:means], _nonempty(mpts); color = isempty(mcol) ? [NaN32] : mcol, colorrange = lims)
    _push_rings!(c, ps, xs, ys)
    c.points = collect(zip(xs, ys))
    ax.xlabel[], ax.ylabel[] = xl, yl
    ax.title[] = "Color: " * _metric_label(c.metric, ps) * _metric_notes(a, metric, c.metric) * (spread ? "\nreplicates are spread around their condition" : "")
    f.cb_limits[] = lims
    f.cb_label[] = any(isfinite, metric[ok]) ? _metric_label(c.metric, ps) : "$(_metric_base_label(c.metric, ps.session)): no finite values"
    Makie.reset_limits!(ax)
    return nothing
end

pick_at(c::ParameterMapCanvas, ps::PlotState, pos) = _nearest_member(c, ps, pos)
