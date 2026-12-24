# What the built-in plots draw, computed from runs alone: no session, no browser, no axis. The canvases of the
# app and the Makie recipes (`phaseportrait`, `timeseriesplot`, `fieldslice`) share this code.

"""
    PlotFrame

One complete picture for a recipe, or a part of it. A frame is never changed after it was made, so a plot that
is handed the same frame again has nothing to do.
"""
abstract type PlotFrame end
# Makie asks this before it recomputes a plot. Its default compares all numbers.
Makie.ComputePipeline.is_same(a::T, b::T) where {T <: PlotFrame} = a === b

const NO_COLOR = Makie.RGBAf(0, 0, 0, 0)
_nan_point(::Type{P}) where {P} = P(ntuple(_ -> NaN32, length(P)))

# Row `i` of a path, `0` for a break.
_path_point(::Type{P}, cols, i::Int) where {P} = i == 0 ? _nan_point(P) : P(ntuple(k -> _f32(cols[k][i]), length(P)))

# Speed of the state, ‖Δu/Δt‖, at every frame.
function speed_values(a::AbstractRunAdapter)
    n, ts = frame_count(a), Float64.(run_times(a))
    out = zeros(Float64, n)
    for i in 2:n
        dt, u1, u0 = ts[i] - ts[i - 1], state_at(a, i), state_at(a, i - 1)
        s = sum(k -> abs2(Float64(abs(u1[k] - u0[k]))), eachindex(u1); init = 0.0)
        out[i] = dt != 0 ? sqrt(s) / abs(dt) : NaN
    end
    n >= 2 && (out[1] = out[2])
    return out
end

# 1 where a quantity grows, 0 where it falls.
function direction_values(a::AbstractRunAdapter, d::SymbolDescriptor)
    ys = symbol_series(a, d)
    n = length(ys)
    out = zeros(Float64, n)
    for i in 2:n
        out[i] = ys[i] >= ys[i - 1] ? 1.0 : 0.0
    end
    n >= 2 && (out[1] = out[2])
    return out
end

# Curves of several runs in one line plot: separated by NaN points, with a color per point. `curves(adapter)`
# gives tuples of columns: a path through the axes, or with `against_time` a time and a value, finer in the times `window`.
function joined_curves(curves, ::Type{P}, runs; against_time::Bool = true, window = nothing) where {P}
    pts, cols = P[], Makie.RGBAf[]
    for (a, color) in runs, xs in curves(a)
        for i in (against_time ? series_indices(xs[1], xs[2], window; maxn = OVERLAY_POINTS) : path_indices(xs; maxn = MAX_PATH_POINTS ÷ 2))
            push!(pts, _path_point(P, xs, i))
            push!(cols, color)
        end
        push!(pts, _nan_point(P))
        push!(cols, color)
    end
    isempty(pts) && (push!(pts, _nan_point(P)); push!(cols, NO_COLOR))
    return pts, cols
end
