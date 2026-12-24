"""
    CompareCanvas(spec::CompareSpec)

The selected member (A) next to another one (B): states, phase plane or field at the time cursor, with
the difference of the metric. B is the member selected before, or a pinned one. Until a member was
selected before, another one stands in for it and the headline says so (`b_selected`).
"""
mutable struct CompareCanvas <: AbstractMetricCanvas
    const spec::CompareSpec
    const fig::EnsembleBlocks
    metric::Union{Nothing, Metric}
    with::Symbol
    kind::Symbol      # :summary, :field2d, :field1d, :phase or :series
    a::Int
    b::Int
    a_selected::Bool
    b_selected::Bool
    const headline::Observable{String}
end
CompareCanvas(spec::CompareSpec) = CompareCanvas(spec, EnsembleBlocks(), nothing, spec.with, :series, 1, 1, false, false, Observable(""))

make_canvas(spec::CompareSpec, ::EnsembleAdapter) = CompareCanvas(spec)
canvas_spec(c::CompareCanvas, ::PlotState) = CompareSpec(; c.with, metric = metric_name(c.metric), c.metric.reduce)
uses_cursor(c::CompareCanvas) = c.kind !== :summary

function setup!(c::CompareCanvas, ps::PlotState)
    a = ps.session.adapter::EnsembleAdapter
    c.kind = _compare_kind(a)
    # the members selected in this session, also before this plot existed; the last one is first
    seen = unique!([something(selected_member(ps), Int[]); reverse(ps.session.members_seen)])
    c.a_selected, c.b_selected = !isempty(seen), length(seen) >= 2
    c.a = c.a_selected ? seen[1] : 1
    c.b = c.b_selected ? seen[2] : member_count(a) == 1 ? 1 : c.a == 1 ? 2 : 1
    c.with === :previous || _pinned_member(ps, c.with)
    return invoke(setup!, Tuple{AbstractMetricCanvas, PlotState}, c, ps)
end

function _pinned_member(ps::PlotState, id::Symbol)
    it = find_item(ps.session, id)
    it isa PinnedItem || throw(ArgumentError("`$id` is not a pinned member"))
    return it.item.provenance.source.member
end

function set_own_option!(c::CompareCanvas, ps::PlotState; with::Symbol = c.with)
    with === :previous || _pinned_member(ps, with)
    c.with = with
    return nothing
end

# A follows the selection and stays when it is cleared; B is the previous A or the pinned member.
function _choose_members!(c::CompareCanvas, ps::PlotState)
    i = something(selected_member(ps), c.a)
    if i != c.a
        c.a_selected && ((c.b, c.b_selected) = (c.a, true))
        c.a = i
        c.b == i && (c.b = i == 1 ? 2 : 1)     # the stand-in for B was selected
    end
    c.a_selected |= selected_member(ps) !== nothing
    if c.with !== :previous
        if any(it -> item_id(it) === c.with, ps.session.items)
            c.b = _pinned_member(ps, c.with)
        else
            c.with = :previous       # it was unpinned
        end
    end
    return nothing
end

function _delta_text(c::CompareCanvas, ps::PlotState)
    vals = try
        metric_values(c.metric, ps)
    catch e
        e isa InterruptException && rethrow()
        return ""
    end
    return "Δ $(_metric_label(c.metric, ps)) = $(_fmt(vals[c.b] - vals[c.a]))"
end

function _update_headline!(c::CompareCanvas, ps::PlotState)
    a = ps.session.adapter::EnsembleAdapter
    tag(k) = a.ok[k] ? "#$k" : (rc = retcode_of(a.members[k]); rc === nothing ? "#$k (failed)" : "#$k (failed: $rc)")
    note = c.with === :previous && !c.b_selected && c.a != c.b ? "no member selected before, showing #$(c.b)" : ""
    c.headline[] = join(filter(!isempty, ["$(tag(c.b)) minus $(tag(c.a))", _delta_text(c, ps), note]), " · ")
    return nothing
end

function _compare_kind(a::EnsembleAdapter)
    a.summary && return :summary
    m = a.members[1]
    if is_field(m)
        u = state_at(m, 1)
        return ndims(u) >= 2 ? :field2d : :field1d
    end
    nstates = count(d -> d.kind === :state, inspectable_symbols(m))
    return nstates >= 2 ? :phase : :series
end

function build!(c::CompareCanvas, ps::PlotState)
    f, t, kind = c.fig, ps.session.theme[], c.kind
    if kind === :summary
        ax = Makie.Axis(f.grid[][1, 1]; title = "Compare", xticks = f.xticks, ylabel = "value")
        push!(f.blocks, ax)
        f.plots[:bars] = Makie.barplot!(ax, Float32[1, 1], Float32[0, 0]; dodge = [1, 2], color = [pick_color(t), series_color(t, 1)])
        return nothing
    end
    axA = Makie.Axis(f.grid[][2, 1]; titlesize = 12)
    axB = Makie.Axis(f.grid[][2, 2]; titlesize = 12)
    push!(f.blocks, axA, axB, Makie.Label(f.grid[][1, 1:2], c.headline; fontsize = 12, color = makie_color(t.fg), tellwidth = false, word_wrap = true))
    if kind === :field2d
        z = fill(NaN32, 2, 2)
        f.plots[:hA] = Makie.heatmap!(axA, _hm_args(z)...; colormap = :viridis, colorrange = (0.0f0, 1.0f0))
        f.plots[:hB] = Makie.heatmap!(axB, _hm_args(z)...; colormap = :viridis, colorrange = (0.0f0, 1.0f0))
        cb = Makie.Colorbar(f.grid[][2, 3]; colormap = f.cb_colormap, limits = f.cb_limits, ticks = f.cb_ticks, label = f.cb_label, width = 12)
        push!(f.blocks, cb)
        for ax in (axA, axB)
            ax.aspect[] = Makie.DataAspect()
        end
    else
        for (ax, key, col) in ((axA, :A, pick_color(t)), (axB, :B, series_color(t, 1)))
            f.plots[Symbol(:ghost, key)] = Makie.lines!(ax, copy(_NAN_LINE); color = (makie_color(t.muted), 0.55), linewidth = 1.2)
            f.plots[Symbol(:line, key)] = Makie.lines!(ax, copy(_NAN_LINE); color = col, linewidth = 2)
            f.plots[Symbol(:cur, key)] = Makie.scatter!(ax, copy(_NAN_LINE); color = makie_color(t.warn), markersize = 12, strokecolor = makie_color(t.plot_fg), strokewidth = 1)
        end
        Makie.linkaxes!(axA, axB)
    end
    Makie.colgap!(f.grid[], 24)
    Makie.rowgap!(f.grid[], 6)
    return nothing
end

function update!(c::CompareCanvas, ps::PlotState)
    a, f, t = ps.session.adapter::EnsembleAdapter, c.fig, ps.session.theme[]
    _choose_members!(c, ps)
    i, j = c.a, c.b
    _update_headline!(c, ps)
    kind = c.kind
    if kind === :summary
        ax = f.blocks[1]
        cands = metric_candidates(a)
        names = [d.label for d in cands]
        va = Float64[_summary_value(a, i, d) for d in cands]
        vb = Float64[_summary_value(a, j, d) for d in cands]
        K = length(cands)
        f.xticks[] = (collect(1:K), names)
        push_plot!(
            f.plots[:bars], Float32[1:K; 1:K], Float32[_f32.(va); _f32.(vb)];
            dodge = [fill(1, K); fill(2, K)], color = [fill(pick_color(t), K); fill(series_color(t, 1), K)]
        )
        ax.title[] = c.headline[] * "\nleft bars: #$i, right bars: #$j"
        Makie.reset_limits!(ax)
        return nothing
    end
    axA, axB = f.blocks[1], f.blocks[2]
    tcur, now = current_time(ps), ps.cursor[]
    # a pinned member has its color everywhere
    pins = Dict(_pins(ps))
    member_color(key) = key === :A ? (i == selected_member(ps) ? pick_color(t) : get(pins, i, pick_color(t))) : get(pins, j, series_color(t, 1))
    mA, mB = a.members[i], a.members[j]
    axA.title[] = "#$i: " * _cond_label(a, i)
    axB.title[] = "#$j: " * _cond_label(a, j)
    if kind === :field2d
        zA = _field_slice2d(state_at(mA, nearest_frame(mA, now)))
        zB = _field_slice2d(state_at(mB, nearest_frame(mB, now)))
        lims = _finite_extrema(vcat(vec(zA), vec(zB)))
        push_plot!(f.plots[:hA], _hm_args(zA)...; colorrange = lims)
        push_plot!(f.plots[:hB], _hm_args(zB)...; colorrange = lims)
        f.cb_limits[] = lims
        f.cb_colormap[] = :viridis
        f.cb_ticks[] = Makie.automatic
        f.cb_label[] = "u @ $(time_label(a))=$(_fmt(tcur))"
    elseif kind === :field1d
        for (ax, m, other, key) in ((axA, mA, mB, :A), (axB, mB, mA, :B))
            u = Float64.(vec(state_at(m, nearest_frame(m, now))))
            g = Float64.(vec(state_at(other, nearest_frame(other, now))))
            push_plot!(f.plots[Symbol(:line, key)], _pts(1:length(u), u); color = member_color(key))
            push_plot!(f.plots[Symbol(:ghost, key)], _pts(1:length(g), g))
            push_plot!(f.plots[Symbol(:cur, key)], [Makie.Point2f(NaN32, NaN32)])
            ax.xlabel[] = "site"
            ax.ylabel[] = "u @ $(time_label(a))=$(_fmt(tcur))"
        end
    else
        for (ax, m, other, key) in ((axA, mA, mB, :A), (axB, mB, mA, :B))
            xs, ys, xl, yl = _member_curve(m, kind)
            gx, gy, _, _ = _member_curve(other, kind)
            push_plot!(f.plots[Symbol(:line, key)], _thinned(xs, ys, kind); color = member_color(key))
            push_plot!(f.plots[Symbol(:ghost, key)], _thinned(gx, gy, kind))
            q = nearest_frame(m, now)
            push_plot!(f.plots[Symbol(:cur, key)], [Makie.Point2f(_f32(xs[q]), _f32(ys[q]))])
            ax.xlabel[] = xl
            ax.ylabel[] = yl
        end
    end
    Makie.reset_limits!(axA)
    Makie.reset_limits!(axB)
    return nothing
end
