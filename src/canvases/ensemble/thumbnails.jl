const MAX_THUMBNAILS = 36
const THUMB_PIXELS = 48

"""
    ThumbnailCanvas(spec::ThumbnailSpec)

One miniature per condition at the time cursor (the first $MAX_THUMBNAILS), all with the same scales. The
selected condition has a border; a click selects a condition.
"""
mutable struct ThumbnailCanvas <: AbstractEnsembleCanvas
    const spec::ThumbnailSpec
    const fig::EnsembleBlocks
    thumb::Any       # (; ncols, nrows, K, kind) of the grid
end
ThumbnailCanvas(spec::ThumbnailSpec) = ThumbnailCanvas(spec, EnsembleBlocks(), nothing)

make_canvas(spec::ThumbnailSpec, ::EnsembleAdapter) = ThumbnailCanvas(spec)
accepts_overlays(::ThumbnailCanvas) = false
canvas_spec(c::ThumbnailCanvas, ::PlotState) = c.spec

function _thumb_kind(a::EnsembleAdapter)
    m = a.members[1]
    if is_field(m)
        return ndims(state_at(m, 1)) >= 2 ? :field2d : :kymo
    end
    return count(d -> d.kind === :state, inspectable_symbols(m)) >= 2 ? :phase : :series
end

function build!(c::ThumbnailCanvas, ps::PlotState)
    a, f, t = ps.session.adapter::EnsembleAdapter, c.fig, ps.session.theme[]
    K = min(length(a.conditions), MAX_THUMBNAILS)
    ncols = max(1, ceil(Int, sqrt(K)))
    nrows = max(1, cld(K, ncols))
    c.thumb = (; ncols, nrows, K, kind = _thumb_kind(a))
    title = length(a.conditions) > MAX_THUMBNAILS ? "One member per condition (first $MAX_THUMBNAILS of $(length(a.conditions)) conditions)" : "One member per condition"
    ax = Makie.Axis(f.grid[][1, 1]; title, aspect = Makie.DataAspect())
    Makie.hidedecorations!(ax)
    Makie.hidespines!(ax)
    push!(f.blocks, ax)
    if c.thumb.kind in (:field2d, :kymo)
        f.plots[:img] = Makie.heatmap!(ax, Float32[0.5, 1.5], Float32[0.5, 1.5], fill(NaN32, 2, 2); colormap = :viridis, colorrange = (0.0f0, 1.0f0), nan_color = (:white, 0.0))
        cb = Makie.Colorbar(f.grid[][1, 2]; colormap = f.cb_colormap, limits = f.cb_limits, ticks = f.cb_ticks, label = f.cb_label, width = 12)
        push!(f.blocks, cb)
        Makie.colgap!(f.grid[], 28)
    else
        f.plots[:frames] = Makie.lines!(ax, copy(_NAN_LINE); color = (makie_color(t.border), 0.9), linewidth = 1)
        f.plots[:lines] = Makie.lines!(ax, copy(_NAN_LINE); color = series_color(t, 1), linewidth = 1.6)
        f.plots[:cursor] = Makie.scatter!(ax, copy(_NAN_LINE); color = makie_color(t.warn), markersize = 7)
    end
    f.plots[:labels] = Makie.text!(ax, copy(_NAN_LINE); text = [""], align = (:left, :top), fontsize = 10, color = makie_color(t.plot_fg))
    f.plots[:border] = Makie.lines!(ax, copy(_NAN_LINE); color = pick_color(t), linewidth = 3)
    wire_axis_clicks!(pos -> handle_click!(ps, pos), ax, ps)
    return nothing
end

# cell (k) occupies [x0, x0 + 1] × [y0, y0 + 1] with x0 = col - 1, y0 = nrows - row
function _cell_origin(k::Int, ncols::Int, nrows::Int)
    row, col = fldmod1(k, ncols)
    return Float64(col - 1), Float64(nrows - row)
end

const _TH_PLOT = (0.06, 0.94, 0.04, 0.76)  # x0, x1, y0, y1 of the plot region inside a cell

function _sample_nearest(z::AbstractMatrix, w::Int, h::Int)
    nx, ny = size(z)
    out = Matrix{Float32}(undef, w, h)
    for jj in 1:h, ii in 1:w
        out[ii, jj] = Float32(z[clamp(round(Int, (ii - 0.5) * nx / w + 0.5), 1, nx), clamp(round(Int, (jj - 0.5) * ny / h + 0.5), 1, ny)])
    end
    return out
end

function _thumb_matrix(m::SolutionAdapter, kind::Symbol, now::AbstractCursor)
    if kind === :field2d
        return _field_slice2d(state_at(m, nearest_frame(m, now)))
    end
    # kymograph: space × time up to the cursor (full history shown, cursor marked by border)
    idx = plot_indices(frame_count(m); maxn = THUMB_PIXELS)
    return reduce(hcat, [Float32.(vec(state_at(m, i))) for i in idx])
end

function update!(c::ThumbnailCanvas, ps::PlotState)
    a, f = ps.session.adapter::EnsembleAdapter, c.fig
    th = c.thumb
    th === nothing && return nothing
    ax = f.blocks[1]
    tcur, now = current_time(ps), ps.cursor[]
    ncols, nrows, K = th.ncols, th.nrows, th.K
    px0, px1, py0, py1 = _TH_PLOT
    labels, lpos = String[], Makie.Point2f[]
    reps, shown = Int[], selected_member(ps)
    for k in 1:K
        cg = a.conditions[k]
        push!(reps, shown !== nothing && shown in cg.members ? shown : _representative(a, cg))
        x0, y0 = _cell_origin(k, ncols, nrows)
        l = cg.label
        l = length(l) > 26 ? first(l, 25) * "…" : l
        push!(labels, (a.ok[reps[end]] ? "" : "✗ ") * l)
        push!(lpos, Makie.Point2f(x0 + px0, y0 + 0.98))
    end
    if th.kind in (:field2d, :kymo)
        W, H = THUMB_PIXELS, THUMB_PIXELS
        cw = round(Int, W / (px1 - px0))
        ch = round(Int, H / (py1 - py0))
        Z = fill(NaN32, ncols * cw, nrows * ch)
        for k in 1:K
            z = _sample_nearest(_thumb_matrix(a.members[reps[k]], th.kind, now), W, H)
            x0, y0 = _cell_origin(k, ncols, nrows)
            i0 = round(Int, x0 * cw + px0 * cw)
            j0 = round(Int, y0 * ch + py0 * ch)
            Z[(i0 + 1):(i0 + W), (j0 + 1):(j0 + H)] .= z
        end
        xs = Float32[(i - 0.5) / cw for i in 1:size(Z, 1)]
        ys = Float32[(j - 0.5) / ch for j in 1:size(Z, 2)]
        lims = _finite_extrema(Z)
        push_plot!(f.plots[:img], xs, ys, Z; colorrange = lims)
        f.cb_limits[] = lims
        f.cb_colormap[] = :viridis
        f.cb_ticks[] = Makie.automatic
        f.cb_label[] = th.kind === :kymo ? "u (space × time)" : "u @ $(time_label(a))=$(_fmt(tcur))"
    else
        # normalize every curve with global extrema so thumbnails are comparable
        curves = [_member_curve(a.members[r], th.kind) for r in reps]
        xlo, xhi = _finite_extrema(reduce(vcat, [cv[1] for cv in curves]))
        ylo, yhi = _finite_extrema(reduce(vcat, [cv[2] for cv in curves]))
        pts, cur, frames = Makie.Point2f[], Makie.Point2f[], Makie.Point2f[]
        for k in 1:K
            xs, ys = curves[k][1], curves[k][2]
            x0, y0 = _cell_origin(k, ncols, nrows)
            sx(x) = x0 + px0 + (px1 - px0) * (x - xlo) / (xhi - xlo)
            sy(y) = y0 + py0 + (py1 - py0) * (y - ylo) / (yhi - ylo)
            append!(pts, _thinned(sx.(xs), sy.(ys), th.kind; maxn = 400))
            push!(pts, Makie.Point2f(NaN32, NaN32))
            q = nearest_frame(a.members[reps[k]], now)
            push!(cur, Makie.Point2f(_f32(sx(xs[q])), _f32(sy(ys[q]))))
            for (u, v) in ((0, 0), (1, 0), (1, 1), (0, 1), (0, 0))
                push!(frames, Makie.Point2f(x0 + px0 + (px1 - px0) * u, y0 + py0 + (py1 - py0) * v))
            end
            push!(frames, Makie.Point2f(NaN32, NaN32))
        end
        push_plot!(f.plots[:lines], pts)
        push_plot!(f.plots[:cursor], cur)
        push_plot!(f.plots[:frames], frames)
    end
    push_plot!(f.plots[:labels], lpos; text = labels)
    ka = shown === nothing ? 0 : a.member_condition[shown]
    if 1 <= ka <= K
        x0, y0 = _cell_origin(ka, ncols, nrows)
        b = Makie.Point2f[(x0 + 0.02, y0 + 0.01), (x0 + 0.98, y0 + 0.01), (x0 + 0.98, y0 + 0.99), (x0 + 0.02, y0 + 0.99), (x0 + 0.02, y0 + 0.01)]
        push_plot!(f.plots[:border], b)
    else
        push_plot!(f.plots[:border], [Makie.Point2f(NaN32, NaN32)])
    end
    Makie.limits!(ax, 0, ncols, 0, nrows)
    return nothing
end

function pick_at(c::ThumbnailCanvas, ps::PlotState, pos)
    th = c.thumb
    col, row = floor(Int, pos[1]) + 1, th.nrows - floor(Int, pos[2])
    (1 <= col <= th.ncols && 1 <= row <= th.nrows) || return NoSelection()
    k = (row - 1) * th.ncols + col
    return k <= th.K ? ConditionSelection(ps.session.active_item[], k) : NoSelection()
end
