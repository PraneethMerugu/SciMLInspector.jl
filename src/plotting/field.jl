# Field plot: frames and recipe. A field over one index is drawn against time (a kymograph), over two as an image
# at one time, over three as a slice.

struct FieldFrame <: PlotFrame
    xs::Vector{Float32}
    ys::Vector{Float32}
    values::Matrix{Float32}
    colorrange::Tuple{Float32, Float32}
    diverging::Bool                   # colors with zero in the middle
    xlabel::String
    ylabel::String
    note::String                      # after the title: non-finite values, or no data at the cursor
end

const KYMOGRAPH_COLUMNS = 600
const SIGN_RANGE = (-0.5f0, 2.5f0)

# Magnitude of the gradient along `dims`, in units per cell.
function _gradmag(u::AbstractArray{<:Real}, dims = 1:ndims(u))
    out = zeros(Float64, size(u))
    for d in dims
        n = size(u, d)
        n < 2 && continue
        for I in CartesianIndices(u)
            k = I[d]
            lo = k > 1 ? k - 1 : k
            hi = k < n ? k + 1 : k
            Ilo = Base.setindex(I, lo, d)
            Ihi = Base.setindex(I, hi, d)
            g = (Float64(u[Ihi]) - Float64(u[Ilo])) / (hi - lo)
            out[I] += g^2
        end
    end
    return sqrt.(out)
end

function _sign_cat(u::AbstractArray{<:Real})
    m = _largest(u)
    tol = 1.0e-12 * max(m, 1.0e-300)
    return [x < -tol ? 0.0 : x > tol ? 2.0 : 1.0 for x in u]
end

# What the colors show at frame `i`: the field itself or something made from it. `expr` is a compiled expression.
# The gradient is that within the slices along `axis`: the third axis may count species and not places.
function field_values(a::AbstractRunAdapter, id::Symbol, i::Integer; expr = nothing, axis::Integer = 3)
    u = _real_part(state_at(a, i))
    id === :value && return u
    id === :delta_t0 && return Float64.(u) .- Float64.(_real_part(start_frame(a).u))
    id === :gradient && return _gradmag(u, _slice_dims(ndims(u), axis))
    id === :sign && return _sign_cat(u)
    id === :expr || throw(ArgumentError("a field shows :value, :delta_t0, :gradient, :sign or an expression; got :$id"))
    expr === nothing && throw(SafeExprError("Set an expression first (Expression → Eval)"))
    v = evaluate_expr(a, expr, i)
    v isa AbstractArray && size(v) == size(u) && return Float64.(v)
    v isa Real && return fill(Float64(v), size(u))
    throw(SafeExprError("Field expression must be elementwise over `u` (got $(typeof(v)))"))
end

# The matrix that is drawn: all of a 2-D array, slice `index` along `axis` of a 3-D one.
function field_slice(arr::AbstractArray, axis::Integer, index::Integer)
    ndims(arr) == 2 && return arr
    ndims(arr) == 3 && return selectdim(arr, axis, clamp(index, 1, size(arr, axis)))
    # higher dims: first 2-D slice
    return arr[:, :, ntuple(_ -> 1, ndims(arr) - 2)...]
end
_slice_matrix(arr, axis, index) = Float32[_f32(x) for x in field_slice(arr, axis, index)]
_slice_dims(n::Integer, axis::Integer) = n == 3 ? [d for d in 1:3 if d != axis] : collect(1:min(n, 2))
_slice_axes(n::Integer, axis::Integer) = n == 3 ? Tuple("axis $d" for d in _slice_dims(n, axis)) : ("i", "j")
_has_sign(id::Symbol) = !(id in (:sign, :gradient))
_field_colors(id::Symbol, diverging::Bool) = id === :delta_t0 || (diverging && _has_sign(id))
_color_limits(lims, centered::Bool) = centered ? (m = maximum(abs, lims); (-m, m)) : lims

# Non-finite cells are drawn in the danger color (heatmaps leave NaN transparent, so an
# all-NaN/Inf frame would otherwise look like an empty plot) and counted in the title.
function _field_note(vals::AbstractArray)
    nbad = count(!isfinite, vals)
    nbad == 0 && return ""
    nbad == length(vals) && return "no finite values (NaN/Inf)"
    return "$nbad non-finite value$(nbad == 1 ? "" : "s") (NaN/Inf, red)"
end

const RANGE_SECONDS = 1.0      # time to look for the range of a run, at most

# Smallest and largest value over the frames `1:n`: of all of them, or of an even sample when that takes longer than
# `seconds` or `maxn` limits it. `values_at(i)` is an array; the frame `shown` always counts. `(range, all frames?)`.
function field_range(values_at, n::Integer; shown::Integer = n, maxn::Integer = typemax(Int), seconds::Real = RANGE_SECONDS)
    lims, stop, seen = _extended((Inf32, -Inf32), values_at(shown)), time() + seconds, 0
    # every 64th frame, then those halfway between, ... so that stopping early leaves an even sample
    step = max(nextpow(2, cld(n, 200)), 1)
    for (first_, by) in [(1, step); [(1 + step >> k, step >> (k - 1)) for k in 1:trailing_zeros(step)]], i in first_:by:n
        (seen >= maxn || time() > stop) && return _finite_extrema([lims...]), false
        lims = _extended(lims, values_at(i))
        seen += 1
    end
    return _finite_extrema([lims...]), true
end

function _extended((lo, hi)::Tuple{Float32, Float32}, values_)
    for x in values_
        y = _f32(x)
        lo, hi = ifelse(y < lo, y, lo), ifelse(y > hi, y, hi)       # false for NaN
    end
    return lo, hi
end

# A field over one index against time. `values_at(i)` gives the values of frame `i`.
function kymograph_frame(a::AbstractRunAdapter, id::Symbol, values_at; diverging::Bool = false)
    idx = plot_indices(frame_count(a); maxn = KYMOGRAPH_COLUMNS)
    ts = run_times(a)
    vals = Matrix{Float32}(undef, length(idx), length(state_at(a, 1)))
    for (k, i) in enumerate(idx)
        vals[k, :] .= _f32.(vec(values_at(i)))
    end
    xs = Float32[_f32(ts[i]) for i in idx]
    if length(xs) == 1
        xs, vals = Float32[xs[1], xs[1] + 1.0f0], vcat(vals, vals)
    end
    centered = _field_colors(id, diverging)
    lims = id === :sign ? SIGN_RANGE : _color_limits(_finite_extrema(vals), centered)
    skipped = length(idx) < frame_count(a) ? "$(length(idx)) of $(frame_count(a)) frames, evenly spaced" : ""
    note = join(filter(!isempty, [_field_note(vals), skipped]), " · ")
    return FieldFrame(xs, Float32.(axes(vals, 2)), vals, lims, centered, time_label(a), "index", note)
end

# A field at one time. `range` are the color limits before they are centered.
function image_frame(vals::Matrix{Float32}, id::Symbol, range, labels; diverging::Bool = false, note::AbstractString = "")
    centered = _field_colors(id, diverging)
    lims = id === :sign ? SIGN_RANGE : _color_limits(range, centered)
    return FieldFrame(
        Float32.(axes(vals, 1)), Float32.(axes(vals, 2)), vals, lims, centered, labels..., join(filter(!isempty, [_field_note(vals), note]), " · ")
    )
end

"""
    fieldslice(solution; at, encoding = :value, range = :global, axis = 3, index = 0, diverging = false)
    fieldslice!(axis, solution; ...)

A solution whose state is an array, as [`inspect`](@ref) draws it: over one index against time, over two as an image
at the time `at` (by default the last), over three as slice `index` along `axis` (`0`: the middle one).

- `encoding`: `:value`, `:delta_t0` (change since the start), `:gradient` (its magnitude, within the slice) or `:sign`.
- `range`: color limits from the whole run (`:global`; a sample of it when looking at every frame takes longer than
  $(RANGE_SECONDS) s) or from what is shown (`:frame`).
- `diverging = true` centers the colors on zero.

`Colorbar(fig[1, 2], plot)` takes its colors from the plot. Works with every Makie backend.
"""
Makie.@recipe FieldSlice (field::FieldFrame, sites::Vector{Makie.Point2f}, cursor::Vector{Float32}) begin
    "Colors; by default `:viridis`, or `:balance` with zero in the middle."
    colormap = Makie.automatic
    "Color of values that are not finite."
    nan_color = :red
    atcolor = :orange
    sitecolor = :magenta
    sitestrokecolor = :white
    visible = true
end

function Makie.plot!(p::FieldSlice)
    map!(f -> (f.xs, f.ys, f.values, f.colorrange), p, :field, [:field_x, :field_y, :field_values, :field_range])
    map!((m, f) -> Ref{Any}(m === Makie.automatic ? (f.diverging ? :balance : :viridis) : m), p, [:colormap, :field], :field_colors)
    map!((t, v) -> v && !isempty(t), p, [:cursor, :visible], :cursor_on)
    Makie.heatmap!(p, p.field_x, p.field_y, p.field_values; colormap = p.field_colors, colorrange = p.field_range, nan_color = p.nan_color, visible = p.visible)
    Makie.vlines!(p, p.cursor; color = p.atcolor, linestyle = :dash, linewidth = 1.5, visible = p.cursor_on)
    Makie.scatter!(p, p.sites; marker = :cross, markersize = 16, color = p.sitecolor, strokewidth = 1, strokecolor = p.sitestrokecolor, visible = p.visible)
    return p
end

_heatmap(p::FieldSlice) = only(q for q in p.plots if q isa Makie.Heatmap)
Makie.data_limits(p::FieldSlice) = Makie.data_limits(_heatmap(p))
Makie.boundingbox(p::FieldSlice, space::Symbol = :data) = Makie.boundingbox(_heatmap(p), space)
Makie.extract_colormap(p::FieldSlice) = Makie.extract_colormap(_heatmap(p))
Makie.preferred_axis_type(::Type{<:FieldSlice}, ::FieldFrame, ::Vector{Makie.Point2f}, ::Vector{Float32}) = Makie.Axis

Makie.used_attributes(::Type{<:FieldSlice}, ::Timeseries) = (:at, :encoding, :range, :axis, :index, :diverging)
function Makie.convert_arguments(
        ::Type{<:FieldSlice}, sol::Timeseries; at = nothing, encoding::Symbol = :value, range::Symbol = :global, axis::Integer = 3, index::Integer = 0, diverging::Bool = false
    )
    a = SolutionAdapter(sol)
    u = state_at(a, 1)
    u isa AbstractArray || throw(ArgumentError("`fieldslice` needs a state that is an array"))
    encoding in (:value, :delta_t0, :gradient, :sign) || throw(ArgumentError("`encoding` is :value, :delta_t0, :gradient or :sign; got :$encoding"))
    range in (:global, :frame) || throw(ArgumentError("`range` is :global or :frame; got :$range"))
    at === nothing || frame_at(a, cursor_for(a, at)) !== nothing || throw(ArgumentError("the solution does not cover the time $at"))
    values_at(i) = field_values(a, encoding, i; axis)
    ndims(u) == 1 && return kymograph_frame(a, encoding, values_at; diverging), Makie.Point2f[], at === nothing ? Float32[] : Float32[_f32(at)]
    k = index == 0 && ndims(u) == 3 ? cld(size(u, axis), 2) : index
    shown = at === nothing ? frame_count(a) : frame_at(a, cursor_for(a, at))
    vals = _slice_matrix(values_at(shown), axis, k)
    lims = encoding === :sign ? SIGN_RANGE : range === :frame ? _finite_extrema(vals) :
        first(field_range(i -> field_slice(values_at(i), axis, k), frame_count(a); shown))
    return image_frame(vals, encoding, lims, _slice_axes(ndims(u), axis); diverging), Makie.Point2f[], Float32[]
end
