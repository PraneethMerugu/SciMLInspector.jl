# Helpers shared by the built-in canvases.

const MAX_PLOT_POINTS = 4000

"""
    plot_indices(n; maxn = MAX_PLOT_POINTS) -> Vector{Int}

Evenly strided indices `1:n` capped at `maxn`, always including the last index. For frames, not for curves: of
an oscillation a stride draws another one (`series_indices`, `path_indices`).
"""
function plot_indices(n::Integer; maxn::Integer = MAX_PLOT_POINTS)
    n <= 0 && return Int[]
    n <= maxn && return collect(1:n)
    idx = unique!(round.(Int, range(1, n; length = maxn)))
    idx[end] == n || push!(idx, n)
    return idx
end

"""
    series_indices(ys; maxn = MAX_PLOT_POINTS) -> Vector{Int}

The rows of a curve against time to draw. Of more than `maxn` values every interval keeps its smallest and its
largest, so a fast oscillation becomes the band it fills and a single spike stays. Every break (values that are not
finite) stays, too, in addition to `maxn`.
"""
function series_indices(ys::AbstractVector{<:Real}; maxn::Integer = MAX_PLOT_POINTS)
    n = length(ys)
    n <= maxn && return collect(1:n)
    out, sorted = Int[1], true
    sizehint!(out, maxn + 2)
    size_ = cld(2n, maxn)
    for a in 1:size_:n
        lo = hi = 0
        ylo = yhi = zero(eltype(ys))
        @inbounds for i in a:min(a + size_ - 1, n)
            y = ys[i]
            if !isfinite(y)
                (i == 1 || isfinite(ys[i - 1])) && (append!(out, (max(i - 1, 1), i)); sorted = false)
            else
                i == 1 || isfinite(ys[i - 1]) || (push!(out, i); sorted = false)
                (lo == 0 || y < ylo) && ((lo, ylo) = (i, y))
                (hi == 0 || y > yhi) && ((hi, yhi) = (i, y))
            end
        end
        lo == 0 && continue
        i, j = minmax(lo, hi)
        i == out[end] || push!(out, i)
        i == j || push!(out, j)
    end
    out[end] == n || push!(out, n)
    return sorted ? out : unique!(sort!(out))
end

# The same with the full number of rows for the times `window` (`nothing` for all), and a quarter of it for the rest.
function series_indices(ts, ys, window; maxn::Integer = MAX_PLOT_POINTS)
    (window === nothing || length(ys) <= maxn) && return series_indices(ys; maxn)
    back = ts[end] < ts[1]
    from, to = back ? reverse(window) : window
    a, b = max(searchsortedlast(ts, from; rev = back), 1), min(searchsortedfirst(ts, to; rev = back), length(ts))
    a < b || return series_indices(ys; maxn)
    rest = filter!(i -> !(a <= i <= b), series_indices(ys; maxn = maxn ÷ 4))
    return sort!(append!(rest, a - 1 .+ series_indices(view(ys, a:b); maxn)))
end

const PATH_CELLS = (512, 512, 256)        # cells per axis for one, two and three axes: about two pixels, less than a line is wide
const MAX_PATH_POINTS = 24_000            # more than for a series, because a coarser grid leaves gaps one can see

"""
    path_indices(cols; maxn = MAX_PATH_POINTS) -> Vector{Int}

The rows of a path through two or three axes to draw, with `0` for a break. Paths of more than $(MAX_PLOT_POINTS) rows leave out the parts that run
through the same cells of a fine grid as a later part, which would be drawn over them. If more than `maxn` are left, rows go where the path is nearly
straight, and only then is the grid made coarser, so that parts close to a later one can be missing. What is drawn is
the path: between two rows that are joined it stays within about a cell of the line between them. A stride would join states far from each other.
"""
function path_indices(cols; maxn::Integer = MAX_PATH_POINTS)
    n = length(cols[1])
    n <= min(maxn, MAX_PLOT_POINTS) && return collect(1:n)
    path = _unit_path(Tuple(cols), Tuple(Float64.(_finite_extrema(c)) for c in cols))
    cells = PATH_CELLS[length(cols)]
    while true
        out = _uncovered(path, cells, max(cells, PATH_CELLS[length(cols)] ÷ 2))
        length(out) <= maxn && return out
        out = _straightened(path, out, 0.25 / cells)
        (length(out) <= maxn || cells == 1) && return out
        cells = 3cells ÷ 4
    end
end

# Leave out rows that lie within `tol` of the line between their neighbors that stay. At most `STRAIGHT` in a row, which bounds the work.
const STRAIGHT = 32
function _straightened(path::Vector{NTuple{N, Float64}}, rows::Vector{Int}, tol::Float64) where {N}
    out, i, n = Int[], 1, length(rows)
    while i <= n
        push!(out, rows[i])
        (i == n || rows[i] == 0) && (i += 1; continue)
        j = i + 1
        while j < n && rows[j] != 0 && rows[j + 1] != 0 && j - i < STRAIGHT &&
                all(k -> _off_line(path[rows[k]], path[rows[i]], path[rows[j + 1]]) <= tol, (i + 1):j)
            j += 1
        end
        i = j
    end
    return out
end
function _off_line(x::NTuple{N, Float64}, a::NTuple{N, Float64}, b::NTuple{N, Float64}) where {N}
    d, e = b .- a, x .- a
    l = sum(abs2, d)
    s = l == 0 ? 0.0 : clamp(sum(d .* e) / l, 0.0, 1.0)
    return sqrt(sum(abs2, e .- s .* d))
end

# The path scaled to the unit box.
_unit_path(cols::NTuple{N, AbstractVector}, boxes::NTuple{N, Tuple{Float64, Float64}}) where {N} =
    [map((c, (lo, hi)) -> (Float64(@inbounds c[i]) - lo) / (hi - lo), cols, boxes) for i in eachindex(cols[1])]

_cell(x::NTuple{N, Float64}, cells::Int) where {N} = CartesianIndex(map(v -> clamp(unsafe_trunc(Int, v * cells) + 1, 1, cells), x))

# Mark the cells on the way from `x` to `y`; whether one of them was new.
function _mark!(drawn::BitArray{N}, x::NTuple{N, Float64}, y::NTuple{N, Float64}, cells::Int) where {N}
    d = y .- x
    steps, new = max(1, ceil(Int, cells * maximum(abs, d))), false
    for s in 0:steps
        c = _cell(x .+ d .* (s / steps), cells)
        @inbounds drawn[c] || (new = drawn[c] = true)
    end
    return new
end

# Row numbers from the last to the first, because later parts are drawn over earlier ones.
# `cells` decides what is covered, `fine` what is near enough to join.
function _uncovered(path::Vector{NTuple{N, Float64}}, cells::Int, fine::Int) where {N}
    drawn = falses(ntuple(_ -> cells, Val(N)))
    out, near = Int[], false          # whether the path has stayed in the cell (of `fine`) of the last row in `out` since
    from = CartesianIndex(ntuple(_ -> 0, Val(N)))
    for i in (length(path) - 1):-1:1
        x, y = path[i], path[i + 1]
        all(isfinite, x) && all(isfinite, y) || (near = false; continue)
        if _mark!(drawn, x, y, cells)
            near || (isempty(out) || push!(out, 0); push!(out, i + 1))
            push!(out, i)
            near, from = true, _cell(x, fine)
        else
            near = near && _cell(x, fine) == from
        end
    end
    return reverse!(out)
end

_f32(x::Real) = isfinite(x) ? Float32(x) : NaN32
_f32(x::Complex) = _f32(real(x))      # labeled so, see `_name_real_parts`
_f32(x) = NaN32

function _finite_extrema(v::AbstractArray; default = (0.0f0, 1.0f0))
    lo, hi = Inf32, -Inf32
    for x in v
        isfinite(x) || continue
        lo = min(lo, Float32(x))
        hi = max(hi, Float32(x))
    end
    isfinite(lo) || return default
    if lo == hi
        d = max(abs(lo) * 0.05f0, 1.0f-3)
        return (lo - d, hi + d)
    end
    return (lo, hi)
end

"""
    categorical_colorbar(labels, colors) -> (limits, colormap, ticks)

Colorbar settings for `K` categories encoded as values `0:K-1` (invariant 4: assign the
results to `Observable{Any}` attributes).
"""
function categorical_colorbar(labels::Vector{String}, colors)
    K = length(labels)
    lims = (-0.5f0, Float32(K) - 0.5f0)
    # A stepped *continuous* colormap (K solid blocks) rather than `cgrad(...; categorical =
    # true)`: switching a live Colorbar between continuous and banded mapping types makes
    # Makie observe a transient banded-without-mapping state and throw.
    cmap = Makie.RGBAf[Makie.to_color(colors[k]) for k in 1:K for _ in 1:64]
    ticks = (collect(0:(K - 1)), labels)
    return lims, cmap, ticks
end

"""
    wire_axis_clicks!(f, ax, plot)

Call `f(pos)` with the data-space position of a click (press and release within 4 px) on
`ax`. Listeners are tracked in the plot.
"""
function wire_axis_clicks!(f::F, ax, ps::PlotState) where {F}
    press_px = Ref{Any}(nothing)
    ev = Makie.events(ax.scene)
    obs = on(ev.mousebutton) do mb
        mb.button === Makie.Mouse.left || return nothing
        if mb.action === Makie.Mouse.press && Makie.is_mouseinside(ax.scene)
            press_px[] = ev.mouseposition[]
        elseif mb.action === Makie.Mouse.release && press_px[] !== nothing
            p0 = press_px[]
            press_px[] = nothing
            p1 = ev.mouseposition[]
            hypot(Float64(p1[1] - p0[1]), Float64(p1[2] - p0[2])) < 4.0 || return nothing
            Makie.is_mouseinside(ax.scene) || return nothing
            pos = Makie.mouseposition(ax.scene)
            try
                f(Float64[pos[1], pos[2]])
            catch e
                e isa InterruptException && rethrow()
                ps.session.selection_text[] = "Click failed: " * short_error(e)
            end
        end
        return nothing
    end
    track!(ps, obs)
    return obs
end

"""
    series_values(state, desc) -> (ts::Vector{Float64}, ys::Vector{Float64})

Full time series of a scalar symbol for the active item.
"""
function series_values(st::SessionState, d::SymbolDescriptor)
    a = st.adapter
    return Float64.(run_times(a)), symbol_series(a, d)
end

run_color(ps::PlotState, it::AbstractItem) = makie_color(shown_color(ps, it))

# The faint copy of a color: mixed with the background until it just stays readable. It is opaque, because the short
# lines of a curve overlap and would add up to the full color.
ghost_color(hex::AbstractString, t::InspectorTheme) = _ensure_contrast(t.plot_bg, t.plot_bg, hex, 3.0)

# The color of a run. A ghost has a faint copy of it, or gray where the color does not say which run it is.
function shown_color(ps::PlotState, it::AbstractItem)
    st, id = ps.session, item_id(it)
    th = st.theme[]
    is_ghost(st, id) || return item_color(st.appearances[id], th)
    return ghost_color(isempty(compared_items(ps)) ? th.muted : item_color(st.appearances[id], th), th)
end

const OVERLAY_POINTS = 2000   # drawn points per overlaid curve

"""
    dense_values(adapter, desc, ts) -> Vector{Float64} | nothing

`desc` evaluated at arbitrary times `ts` through the run's interpolant, or `nothing` when the
adapter cannot evaluate between saved frames. Used only for drawing: frames, the cursor and
every reported value stay on the saved points.
"""
dense_values(::AbstractRunAdapter, ::SymbolDescriptor, ts) = nothing

const DENSE_TARGET_POINTS = 1500   # drawn points for an interpolated trajectory
const DENSE_MAX_SUBSTEPS = 32      # interpolated points per saved step, at most

"""
    dense_grid(ts) -> (tf, seg, frac) | nothing

Drawing grid that keeps every saved time and adds evenly spaced interpolation points inside
each step, so a curve with few adaptive steps is not drawn as a polyline. `seg[j]` is the
saved frame on the left of `tf[j]` and `frac[j] ∈ [0, 1)` the position inside that step. A time saved
twice, before and after an event, stays two points.
"""
function dense_grid(ts::AbstractVector{<:Real})
    n = length(ts)
    n >= 2 || return nothing
    k = clamp(cld(DENSE_TARGET_POINTS, n - 1), 1, DENSE_MAX_SUBSTEPS)
    k == 1 && return nothing
    tf = Float64[]; seg = Int[]; frac = Float64[]
    sizehint!(tf, (n - 1) * k + 1)
    for i in 1:(n - 1)
        t0, t1 = Float64(ts[i]), Float64(ts[i + 1])
        for j in 0:(t0 == t1 ? 0 : k - 1)
            push!(tf, t0 + (t1 - t0) * j / k); push!(seg, i); push!(frac, j / k)
        end
    end
    push!(tf, Float64(ts[n])); push!(seg, n); push!(frac, 0.0)
    return (tf, seg, frac)
end

"""
    dense_columns(adapter, descs) -> (; t, seg, frac, cols, gaps) | nothing

Columns for `descs` between the frames, on a drawing grid (see `dense_grid`), or `nothing` when
any of them is known only at the frames; then everything is drawn there, so curves stay consistent.
`gaps` are the rows, NaN in every column, at which a curve breaks.
"""
dense_columns(::AbstractRunAdapter, descs) = nothing
function dense_columns(a::SolutionAdapter, descs)
    interpolation_kind(a) === :previous && return _held_columns(a, descs)
    g = dense_grid(run_times(a))
    g === nothing && return nothing
    cols = Vector{Vector{Float64}}(undef, length(descs))
    for (j, d) in enumerate(descs)
        v = dense_values(a, d, g[1])
        v === nothing && return nothing
        cols[j] = _with_saved(a, d, v, g)
    end
    return (; t = g[1], seg = g[2], frac = g[3], cols, gaps = Int[])
end

# At the frames the saved values count: at the time of an event the interpolant only knows the one before it.
function _with_saved(a::SolutionAdapter, d::SymbolDescriptor, v::Vector{Float64}, (_, seg, frac))
    saved = symbol_series(a, d)
    return [frac[j] == 0 ? saved[seg[j]] : v[j] for j in eachindex(v)]
end

# A map or jump process holds its value until the next frame: stairs.
function _held_columns(a::SolutionAdapter, descs)
    all(d -> d.kind in (:independent, :state, :observed, :derived, :element), descs) || return nothing
    ts, n = Float64.(run_times(a)), frame_count(a)
    seg = [cld(j, 2) for j in 1:(2n - 1)]
    t = [ts[cld(j + 1, 2)] for j in 1:(2n - 1)]
    cols = [d.kind === :independent ? t : symbol_series(a, d)[seg] for d in descs]
    return (; t, seg, frac = zeros(2n - 1), cols, gaps = Int[])
end

# What an expression reads: parameters that hold for the whole run, and everything that changes with time.
function _read_by(a::AbstractRunAdapter, c::CompiledExpr)
    fixed = a isa IntegratorAdapter ? SymbolDescriptor[] : filter(d -> d.kind === :parameter, c.used)
    return fixed, setdiff(c.used, fixed)
end

# Values of an expression at every row of the columns `dg` of the symbols `moving`, or `nothing` where it
# is not a number. Rows in `dg.gaps` are breaks.
function _expr_rows(a::AbstractRunAdapter, c::CompiledExpr, dg, moving)
    pars = Dict(d => evaluate_symbol(a, d, 1) for d in first(_read_by(a, c)))
    breaks = Set(dg.gaps)
    cols = Dict(d => dg.cols[j] for (j, d) in enumerate(moving))
    ys = Vector{Float64}(undef, length(dg.t))
    for r in eachindex(ys)
        r in breaks && (ys[r] = NaN; continue)
        v = try
            eval_compiled(c, d -> haskey(pars, d) ? pars[d] : cols[d][r])
        catch e
            e isa InterruptException && rethrow()
            return nothing
        end
        v isa Real || return nothing
        ys[r] = Float64(v)
    end
    return ys
end

# `dense_columns` for descriptors that may be expressions.
function between_frames(a::AbstractRunAdapter, descs)
    any(d -> d.kind === :expr, descs) || return dense_columns(a, descs)
    # the columns of a complex state are its real part, too little for an expression: that is read at the frames
    a isa SolutionAdapter && eltype(first(a.sol.u)) <: Complex && return nothing
    moving = unique(reduce(vcat, [d.kind === :expr ? last(_read_by(a, d.key)) : [d] for d in descs]; init = SymbolDescriptor[]))
    dg = isempty(moving) ? nothing : dense_columns(a, moving)
    dg === nothing && return nothing
    cols = map(descs) do d
        d.kind === :expr ? _expr_rows(a, d.key, dg, moving) : dg.cols[findfirst(==(d), moving)]
    end
    return any(isnothing, cols) ? nothing : merge(dg, (; cols = Vector{Float64}[cols...]))
end
between_frames(a::IntegratorAdapter, descs) = dense_columns(a, descs)      # expressions, too: new steps only

# Times, columns and breaks to draw a run with: between the frames where they are known there.
function drawn_columns(a::AbstractRunAdapter, descs)
    dg = between_frames(a, descs)
    return dg === nothing ? (; t = Float64.(run_times(a)), cols = [symbol_series(a, d) for d in descs], gaps = Int[]) : (; dg.t, dg.cols, dg.gaps)
end

# Per-frame values carried onto the drawing grid (linear inside a step, left value if categorical).
function on_dense_grid(vals::AbstractVector, g; categorical::Bool = false)
    n = length(vals)
    out = Vector{Float64}(undef, length(g.seg))
    for (j, i) in enumerate(g.seg)
        v0 = Float64(vals[i])
        out[j] = (categorical || i == n) ? v0 : v0 + g.frac[j] * (Float64(vals[i + 1]) - v0)
    end
    return out
end

function expr_series(st::SessionState)
    c = st.compiled_expr
    c === nothing && return nothing
    a = st.adapter
    n = frame_count(a)
    ys = Vector{Float64}(undef, n)
    for i in 1:n
        v = try
            evaluate_expr(a, c, i)
        catch e
            e isa InterruptException && rethrow()
            return nothing
        end
        v isa Real || return nothing
        ys[i] = Float64(v)
    end
    return ys
end

# Times, values and breaks to draw the expression with, or `nothing`: between the frames where everything it
# reads is known there.
function expr_curve(st::SessionState)
    c, a = st.compiled_expr, st.adapter
    c === nothing && return nothing
    isempty(last(_read_by(a, c))) && return _at_frames(a, expr_series(st))
    g = between_frames(a, (SymbolDescriptor(Symbol(c.source), c, :expr),))
    return g === nothing ? _at_frames(a, expr_series(st)) : (; g.t, y = g.cols[1], g.gaps)
end
_at_frames(::AbstractRunAdapter, ::Nothing) = nothing
_at_frames(a::AbstractRunAdapter, ys) = (; t = Float64.(run_times(a)), y = ys, gaps = Int[])

"""
    state_component_index(adapter, desc) -> Union{Nothing, Int}

Linear index of a `:state` symbol inside `u`, or `nothing`.
"""
function state_component_index(a::AbstractRunAdapter, d::SymbolDescriptor)
    d.kind === :state || return nothing
    d.key isa Integer && return Int(d.key)
    i = attempt(() -> SII.variable_index(index_provider(a), d.key), nothing, "the index of $(d.label)")
    return i isa Integer ? Int(i) : nothing
end
index_provider(::AbstractRunAdapter) = nothing

"""
    adapter_root(adapter)

Innermost symbolic container behind an adapter (see `symbolic_root`).
"""
adapter_root(a::AbstractRunAdapter) = symbolic_root(index_provider(a))
adapter_root(a::EnsembleAdapter) = adapter_root(a.members[1])

function apply_theme_to_axes!(canvas::AbstractDomainCanvas, t::InspectorTheme)
    for ax in canvas_axes(canvas)
        style_axis!(ax, t)
    end
    return nothing
end

"""
    pick_color(theme)

Color of what is selected: its marks in the plots and its series in the time plot.
"""
pick_color(t::InspectorTheme) = series_color(t, PICK_SLOT)

"""
    handle_click!(plot, pos)

Route a click. With [`InspectTool`](@ref) it selects what [`pick_at`](@ref) finds and moves the
clock: to the clicked time on a time axis, or to the time of the picked state (unless a live run is
being followed). Other tools go to the live controller.
"""
function handle_click!(ps::PlotState, pos)
    canvas, st = ps.canvas, ps.session
    sel = pick_at(canvas, ps, pos)
    if !(ps.tool[] isa InspectTool) && st.on_click !== nothing
        st.on_click(ps, Click(sel, collect(Float64, pos)))
        return nothing
    end
    t = click_time(canvas, ps, pos)
    if t !== nothing
        go_to_time!(ps, t)
    elseif selection_time(sel) !== nothing && !is_following(ps)
        set_cursor!(ps, cursor_for(run_adapter(find_item(st, selection_item(sel))), selection_time(sel)))
    end
    sel isa NoSelection || select!(ps, sel)
    return nothing
end

"""
    push_plot!(plot, args...; attrs...)

Atomic update of a plot's converted arguments and attributes through Makie's ComputePipeline
(`arg1`, `arg2`, ... plus attributes in one `update!` call). Avoids transient length
mismatches between e.g. points and per-point colors.
"""
function push_plot!(plot, args...; attrs...)
    kw = Pair{Symbol, Any}[Pair{Symbol, Any}(Symbol(:arg, i), a) for (i, a) in enumerate(args)]
    for (k, v) in attrs
        push!(kw, Pair{Symbol, Any}(k, v))
    end
    Makie.update!(plot; kw...)
    return nothing
end
