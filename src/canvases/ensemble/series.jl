const MAX_DRAWN_MEMBERS = 80
const AGGREGATE_ABOVE = 50   # more members than this are drawn as condition means unless asked otherwise
const CONDITION_MODES = (:members, :mean, :hidden)

"""
    EnsembleSeriesCanvas(spec::TimeseriesSpec)

One series of an ensemble against time. Every condition is drawn as its members or as its mean (chosen in
the item list), the condition of the selected member with mean ± std, the selected member in the
selection color and pinned members dashed. A click moves the clock.
"""
mutable struct EnsembleSeriesCanvas <: AbstractEnsembleCanvas
    const spec::TimeseriesSpec
    const fig::EnsembleBlocks
    const series::Observable{Vector{SymbolDescriptor}}
end
EnsembleSeriesCanvas(spec::TimeseriesSpec) = EnsembleSeriesCanvas(spec, EnsembleBlocks(), Observable(SymbolDescriptor[]))

make_canvas(spec::TimeseriesSpec, ::EnsembleAdapter) = EnsembleSeriesCanvas(spec)
function canvas_spec(c::EnsembleSeriesCanvas, ps::PlotState)
    return TimeseriesSpec(; idxs = c.series[] == _ensemble_series(ps.session.adapter, nothing) ? nothing : _idx_of.(c.series[]))
end
click_time(::EnsembleSeriesCanvas, ::PlotState, pos) = Float64(pos[1])

# The drawn series: the first one asked for, otherwise the default metric when it has a time course.
function _ensemble_series(a::EnsembleAdapter, idxs)
    idxs === nothing || return resolve_series(a, idxs)[1:1]
    d = _default_metric(a)
    d isa SymbolDescriptor && return [d]
    return default_series(a)[1:min(1, end)]
end

"""
    condition_mode(state, k) -> Symbol

How time plots draw condition `k`: `:members`, `:mean` or `:hidden`.
"""
condition_mode(st::SessionState, k::Integer) = get(st.condition_modes, Int(k)) do
    member_count(st.adapter) > AGGREGATE_ABOVE ? :mean : :members
end

"""
    set_condition_mode!(state, k, mode)
"""
function set_condition_mode!(st::SessionState, k::Integer, mode::Symbol)
    st.adapter isa EnsembleAdapter || throw(ArgumentError("only an ensemble has conditions"))
    checkbounds(st.adapter.conditions, k)
    mode in CONDITION_MODES || throw(ArgumentError("mode must be :members, :mean or :hidden; got :$mode"))
    st.condition_modes[Int(k)] = mode
    st.items_version[] += 1
    return nothing
end

function setup!(c::EnsembleSeriesCanvas, ps::PlotState)
    c.series.val = _ensemble_series(ps.session.adapter, c.spec.idxs)
    track!(ps, on(_ -> redraw!(c, ps), c.series))
    return nothing
end

function build!(c::EnsembleSeriesCanvas, ps::PlotState)
    t, f = ps.session.theme[], c.fig
    ax = Makie.Axis(f.grid[][1, 1]; xlabel = time_label(ps.session.adapter), ylabel = "value")
    push!(f.blocks, ax)
    clear = [Makie.RGBAf(0, 0, 0, 0)]
    p = f.plots
    p[:members] = Makie.lines!(ax, copy(_NAN_LINE); color = clear, linewidth = 1)
    p[:means] = Makie.lines!(ax, copy(_NAN_LINE); color = clear, linewidth = 1.8)
    p[:band] = Makie.band!(ax, Float32[0, 1], Float32[NaN, NaN], Float32[NaN, NaN]; color = (series_color(t, 3), 0.25))
    p[:mean] = Makie.lines!(ax, copy(_NAN_LINE); color = series_color(t, 3), linewidth = 2)
    p[:pins] = Makie.lines!(ax, copy(_NAN_LINE); color = clear, linewidth = 2, linestyle = :dash)
    p[:selected] = Makie.lines!(ax, copy(_NAN_LINE); color = pick_color(t), linewidth = 2.5)
    p[:cursor] = Makie.vlines!(ax, [_cursor_x(ps)]; color = makie_color(t.warn), linestyle = :dash)
    wire_axis_clicks!(pos -> handle_click!(ps, pos), ax, ps)
    return nothing
end

cursor_moved!(c::EnsembleSeriesCanvas, ps::PlotState) = (push_plot!(c.fig.plots[:cursor], [_cursor_x(ps)]); nothing)

const MEMBER_POINTS = 600      # drawn points per member

# A member as it is drawn: at the times all members share, or else at its own. A map or a jump process as stairs.
function _member_line(a::EnsembleAdapter, M::Matrix{Float64}, d::SymbolDescriptor, k::Int)
    m = a.members[k]
    a.shared_grid && interpolation_kind(m) !== :previous && return a.times, M[k, :]
    g = drawn_columns(m, (d,))
    return g.t, g.cols[1]
end

# Curves `((ts, ys), color)` as one with gaps, and one color per point.
function _curves(rows)
    pts, cols = Makie.Point2f[], Makie.RGBAf[]
    for ((ts, ys), col) in rows
        line = _thinned(ts, ys, :series; maxn = MEMBER_POINTS)
        append!(pts, line)
        push!(pts, Makie.Point2f(NaN32, NaN32))
        append!(cols, fill(col, length(line) + 1))
    end
    isempty(pts) && return copy(_NAN_LINE), [Makie.RGBAf(0, 0, 0, 0)]
    return pts, cols
end

function update!(c::EnsembleSeriesCanvas, ps::PlotState)
    st, p, ax = ps.session, c.fig.plots, c.fig.blocks[1]
    isempty(c.series[]) && return nothing
    a, t, d = st.adapter::EnsembleAdapter, st.theme[], first(c.series[])
    M = member_value_matrix(a, d)
    ts = a.times
    sel = selected_member(ps)
    ksel = sel === nothing ? 0 : a.member_condition[sel]
    faint, means, shown = Pair[], Pair[], Int[]
    line(k) = _member_line(a, M, d, k)
    nmembers, whole = 0, true
    for cg in a.conditions
        mode, col = condition_mode(st, cg.id), _condition_color(a, cg.id, t)
        mode === :hidden && continue
        ok = [k for k in cg.members if a.ok[k]]
        if mode === :mean && length(ok) > 1
            if length(means) < MAX_DRAWN_MEMBERS
                g = _group_curve(M, ok)
                push!(means, (ts, g.mean) => Makie.RGBAf(col.r, col.g, col.b, 0.9))
                whole &= g.whole
            end
            append!(shown, ok)
        else
            for k in cg.members
                (nmembers += 1) > MAX_DRAWN_MEMBERS && break
                push!(faint, line(k) => Makie.RGBAf(col.r, col.g, col.b, 0.35))
                push!(shown, k)
            end
        end
    end
    for (key, rows) in ((:members, faint), (:means, means), (:pins, [line(j) => Makie.RGBAf(col) for (j, col) in _pins(ps)]))
        pts, cols = _curves(rows)
        push_plot!(p[key], pts; color = cols)
    end
    ok = ksel == 0 ? Int[] : [k for k in a.conditions[ksel].members if a.ok[k]]
    group = length(ok) > 1 ? _group_curve(M, ok) : (; mean = Float64[], std = Float64[], n = 0, whole = true)
    if group.n > 1
        mu, sd = group.mean, group.std
        # both edges at the same times, so with the extremes of both
        idx = sort!(union(series_indices(mu .- sd; maxn = MEMBER_POINTS), series_indices(mu .+ sd; maxn = MEMBER_POINTS)))
        col = length(a.conditions) in 2:COLORED_CONDITIONS ? _condition_color(a, ksel, t) : series_color(t, 3)
        push_plot!(p[:band], _f32.(ts[idx]), _f32.(mu .- sd)[idx], _f32.(mu .+ sd)[idx]; color = (col, 0.25))
        push_plot!(p[:mean], _thinned(ts, mu, :series; maxn = MEMBER_POINTS); color = col)
    else
        push_plot!(p[:band], Float32[0, 1], Float32[NaN, NaN], Float32[NaN, NaN])
        push_plot!(p[:mean], copy(_NAN_LINE))
    end
    push_plot!(p[:selected], sel === nothing ? copy(_NAN_LINE) : _thinned(line(sel)..., :series; maxn = MEMBER_POINTS))
    ax.ylabel[] = d.label
    rows = unique!([k for k in [shown; [j for (j, _) in _pins(ps)]; something(sel, 1)] if a.ok[k]])
    ylim = all(a.ok) ? nothing : _ok_limits(vec(M[rows, :]))
    ax.title[] = _series_title(ps, d, sel, _stands_for(a, group), length(means), max(0, nmembers - MAX_DRAWN_MEMBERS); whole) * (ylim === nothing ? "" : " · scaled to successful members")
    ax.limits[] = (nothing, ylim)
    Makie.reset_limits!(ax)
    return nothing
end

# How many members a mean stands for, and at which times when it does not have all of them everywhere.
function _stands_for(a::EnsembleAdapter, g)
    g.n > 1 || return ""
    g.whole && return "n=$(g.n)"
    at = findall(!isnan, g.mean)
    isempty(at) && return "n=$(g.n), at no time all of them"
    return "n=$(g.n), all of them only for $(time_label(a)) = $(_fmt(a.times[at[1]])) to $(_fmt(a.times[at[end]]))"
end

function _series_title(ps::PlotState, d::SymbolDescriptor, sel, group::String, nmeans::Int, left::Int; whole::Bool = true)
    parts = String[d.label]
    sel === nothing || push!(parts, "#$sel selected")
    isempty(group) || push!(parts, "mean ± std of its condition ($group)")
    nmeans > 0 && push!(parts, "$nmeans condition mean(s)" * (whole ? "" : " while all their members run"))
    left > 0 && push!(parts, "$left member(s) not drawn")
    return join(parts, " · ")
end
