# Phase portrait: frames and recipe.

struct PhaseCurve{P} <: PlotFrame
    line::Vector{P}
    color::Vector{Float32}                  # one number per point
    colorrange::Tuple{Float32, Float32}
    others::Vector{P}                       # other runs, separated by NaN points
    others_color::Vector{Makie.RGBAf}
end

struct PhaseMarks{P} <: PlotFrame
    at::Vector{P}                           # where the runs are at the cursor
    at_color::Vector{Makie.RGBAf}
    selected::Vector{P}
end

struct VectorField <: PlotFrame
    valid::Bool
    pts::Vector{Makie.Point2f}
    dirs::Vector{Makie.Vec2f}
    gx::Vector{Float32}
    gy::Vector{Float32}
    f1::Matrix{Float32}                     # rates of the two axes; their zero lines are the nullclines
    f2::Matrix{Float32}
    note::String                            # why there is no field where one would expect it
end
_no_field(note::AbstractString) = VectorField(
    false, [Makie.Point2f(0, 0)], [Makie.Vec2f(0, 0)], Float32[0, 1], Float32[0, 1], ones(Float32, 2, 2), ones(Float32, 2, 2), note
)
const NO_FIELD = _no_field("")

_point_type(descs) = length(descs) == 3 ? Makie.Point3f : Makie.Point2f

# `values` colors the curve: one number per frame, or `nothing` for the time. `others` are `adapter => color`.
function phase_curve(a::AbstractRunAdapter, descs; values = nothing, categorical::Bool = false, others = ())
    P = _point_type(descs)
    dg = between_frames(a, descs)          # drawn between the frames where the run is known there
    if dg === nothing
        cols, c = [symbol_series(a, d) for d in descs], something(values, run_times(a))
    else
        cols, c = dg.cols, values === nothing ? dg.t : on_dense_grid(values, dg; categorical)
    end
    idx = path_indices(cols)
    color = Float32[_f32(c[max(i, 1)]) for i in idx]
    line = P[_path_point(P, cols, i) for i in idx]
    drawn(b) = (drawn_columns(b, descs).cols,)
    return PhaseCurve{P}(line, color, categorical ? (-0.5f0, 1.5f0) : _finite_extrema(c), joined_curves(drawn, P, others; against_time = false)...)
end

_state_point(::Type{P}, a::AbstractRunAdapter, descs, i::Integer) where {P} = P((_f32(evaluate_scalar(a, d, i)) for d in descs)...)

# `at` are `(adapter, frame, color)`, `selected` is `(adapter, frame)` or `nothing`.
function phase_marks(descs, at, selected = nothing)
    P = _point_type(descs)
    pts, cols = P[_state_point(P, a, descs, i) for (a, i, _) in at], Makie.RGBAf[c for (_, _, c) in at]
    isempty(pts) && (push!(pts, _nan_point(P)); push!(cols, NO_COLOR))
    return PhaseMarks{P}(pts, cols, P[selected === nothing ? _nan_point(P) : _state_point(P, first(selected), descs, last(selected))])
end

function _rhs_callable(a::AbstractRunAdapter)
    prob = problem_of(a)
    prob isa Union{SciMLBase.ODEProblem, SciMLBase.SDEProblem} || return nothing
    # DAEs carry an explicit (matrix) mass matrix; the identity `I` is not an AbstractMatrix
    mm = hasproperty(prob.f, :mass_matrix) ? prob.f.mass_matrix : nothing
    mm isa AbstractMatrix && return nothing
    return prob
end

# Whether the functions of the problem can be called with the state `u` of a run. With `save_idxs` a solution holds only
# a part, or another order, and a right-hand side with `@inbounds` would read past the end of a part.
function _whole_state(a::AbstractRunAdapter, u)
    a isa SolutionAdapter && saved_components(a) !== nothing && return false
    full = _problem_u0(_inner_problem(problem_of(a)))
    return full isa Union{Number, AbstractArray} && size(u) == size(full)
end

const FIELD_ARROWS = 15       # per axis
const FIELD_NODES = 41        # per axis, for the nullclines

# The ranges of two quantities over some runs, with a margin.
function field_box(adapters, descs)
    return map(descs) do d
        ends = [_finite_extrema(symbol_series(a, d); default = (-1.0f0, 1.0f0)) for a in adapters]
        lo, hi = minimum(first, ends), maximum(last, ends)
        (lo - 0.15f0 * (hi - lo), hi + 0.15f0 * (hi - lo))
    end
end

# Arrows and nullclines of a run whose whole state are the two axes, with the parameters of `frame`; otherwise
# there is no such field in the plane. It covers `box`, two ranges.
function arrow_field(a::AbstractRunAdapter, descs, frame::Integer, t::Real; box = nothing)
    (length(descs) == 2 && !is_field(a) && count(d -> d.kind === :state, inspectable_symbols(a)) == 2) || return NO_FIELD
    prob = _rhs_callable(a)
    i1, i2 = state_component_index(a, descs[1]), state_component_index(a, descs[2])
    (prob === nothing || i1 === nothing || i2 === nothing || i1 == i2) && return NO_FIELD
    u0, p = state_at(a, frame), parameters_at(a, frame)
    u0 isa AbstractVector{<:Real} || return NO_FIELD
    _whole_state(a, u0) || return _no_field("no vector field: the run does not hold the whole state (`save_idxs`)")
    (xlo, xhi), (ylo, yhi) = box === nothing ? field_box((a,), descs) : box
    u = copy(u0)
    du = similar(u)
    iip = SciMLBase.isinplace(prob)
    function rhs(x, y)
        u[i1], u[i2] = x, y
        iip || (r = prob.f(u, p, t); return r[i1], r[i2])
        prob.f(du, u, p, t)
        return du[i1], du[i2]
    end
    return try
        pts, dirs = Makie.Point2f[], Makie.Vec2f[]
        sx, sy = (xhi - xlo) / FIELD_ARROWS, (yhi - ylo) / FIELD_ARROWS
        for x in range(xlo, xhi; length = FIELD_ARROWS), y in range(ylo, yhi; length = FIELD_ARROWS)
            fx, fy = rhs(x, y)
            # scale per axis so arrows have equal visual length on anisotropic axes
            nx, ny = Float64(fx) / sx, Float64(fy) / sy
            m = hypot(nx, ny)
            (isfinite(m) && m > 0) || continue
            push!(pts, Makie.Point2f(x, y))
            push!(dirs, Makie.Vec2f(0.42 * sx * nx / m, 0.42 * sy * ny / m))
        end
        gx, gy = Float32.(range(xlo, xhi; length = FIELD_NODES)), Float32.(range(ylo, yhi; length = FIELD_NODES))
        f1, f2 = (Matrix{Float32}(undef, FIELD_NODES, FIELD_NODES) for _ in 1:2)
        for (i, x) in enumerate(gx), (j, y) in enumerate(gy)
            f1[i, j], f2[i, j] = _f32.(rhs(x, y))
        end
        isempty(pts) || !(sx > 0 && sy > 0) ? NO_FIELD : VectorField(true, pts, dirs, gx, gy, f1, f2, "")
    catch e
        e isa InterruptException && rethrow()
        NO_FIELD
    end
end

"""
    phaseportrait(solution; idxs, encoding = :time, vector_field = true, at = nothing)
    phaseportrait!(axis, solution; ...)

Trajectory of a solution through its state space, as [`inspect`](@ref) draws it: between the saved steps where the
solution can be interpolated, and with arrows and dashed nullclines when the two axes are the whole state of an ODE
or the drift of an SDE. They hold for one time, `at` or else the last one, with the parameters the solution has now: where
the equations depend on time, or a callback changed a parameter, they were different along the rest of the curve.

- `idxs`: two or three axes, as in [`PhaseSpec`](@ref); by default the first three states, or two if there are no more.
- `encoding`: what the color shows, `:time`, `:speed` or `:direction` (whether the first axis grows). `color` sets one
  color for the whole curve instead.
- `at`: a time to mark, and to draw the arrows and nullclines for.

`Colorbar(fig[1, 2], plot)` takes its colors from the curve. Works with every Makie backend.
"""
Makie.@recipe PhasePortrait (curve::PhaseCurve, marks::PhaseMarks, field::VectorField) begin
    "One color for the curve, or `nothing` to color it by `encoding`."
    color = nothing
    colormap = :viridis
    "Width of the curve."
    linewidth = 2.0
    "Width of the curves of other runs."
    others_linewidth = 1.4
    "Size of the marks at a time."
    markersize = 13
    markerstrokecolor = @inherit textcolor :black
    selectedcolor = :magenta
    arrowcolor = (:gray, 0.7)
    "Colors of the nullclines of the first and the second axis."
    nullclinecolors = (:orange, :deepskyblue)
    visible = true
end

function Makie.plot!(p::PhasePortrait)
    map!(p, [:curve, :color], [:curve_line, :curve_numbers, :curve_range]) do c, color
        return color === nothing ? (c.line, c.color, c.colorrange) : (c.line, zeros(Float32, length(c.line)), (0.0f0, 1.0f0))
    end
    map!((map_, color) -> Ref{Any}(color === nothing ? map_ : [Makie.to_color(color), Makie.to_color(color)]), p, [:colormap, :color], :curve_colors)
    map!(c -> (c.others, c.others_color), p, :curve, [:others_line, :others_colors])
    map!(m -> (m.at, m.at_color, m.selected), p, :marks, [:marks_at, :marks_color, :marks_selected])
    if p.curve[] isa PhaseCurve{Makie.Point2f}
        map!((f, on) -> (f.pts, f.dirs, f.gx, f.gy, f.f1, f.f2, f.valid && on), p, [:field, :visible], [:field_pts, :field_dirs, :field_x, :field_y, :field_f1, :field_f2, :field_visible])
        for (k, f) in enumerate((p.field_f1, p.field_f2))
            map!(c -> Makie.to_color(c[k]), p, :nullclinecolors, Symbol(:nullcolor, k))
            Makie.contour!(p, p.field_x, p.field_y, f; levels = [0.0], color = getproperty(p, Symbol(:nullcolor, k)), linewidth = 1.2, linestyle = :dash, visible = p.field_visible)
        end
        Makie.arrows2d!(p, p.field_pts, p.field_dirs; color = p.arrowcolor, shaftwidth = 1.2, tipwidth = 6, tiplength = 6, visible = p.field_visible)
    end
    Makie.lines!(p, p.others_line; color = p.others_colors, linewidth = p.others_linewidth, visible = p.visible)
    Makie.lines!(p, p.curve_line; color = p.curve_numbers, colormap = p.curve_colors, colorrange = p.curve_range, linewidth = p.linewidth, visible = p.visible)
    Makie.scatter!(p, p.marks_selected; color = (:white, 0.0), markersize = 20, strokewidth = 2.5, strokecolor = p.selectedcolor, visible = p.visible)
    Makie.scatter!(p, p.marks_at; color = p.marks_color, markersize = p.markersize, strokewidth = 1.5, strokecolor = p.markerstrokecolor, visible = p.visible)
    return p
end

# The limits of an axis: only what is visible counts, which Makie checks for whole plots but not inside one.
function _shown_box(box, plots)
    bb = Ref(Makie.Rect3d())
    foreach(q -> q.visible[] && Makie.update_boundingbox!(bb, box(q)), plots)
    return bb[]
end
Makie.data_limits(p::PhasePortrait) = _shown_box(Makie.data_limits, p.plots)
Makie.boundingbox(p::PhasePortrait, space::Symbol = :data) = _shown_box(q -> Makie.boundingbox(q, space), p.plots)
Makie.extract_colormap(p::PhasePortrait) = Makie.extract_colormap(only(q for q in p.plots if q isa Makie.Lines && q.color[] isa AbstractVector{Float32}))
Makie.preferred_axis_type(::Type{<:PhasePortrait}, ::PhaseCurve{Makie.Point3f}, ::PhaseMarks, ::VectorField) = Makie.Axis3

const Timeseries = SciMLBase.AbstractTimeseriesSolution
Makie.used_attributes(::Type{<:PhasePortrait}, ::Timeseries) = (:idxs, :encoding, :vector_field, :at)
function Makie.convert_arguments(::Type{<:PhasePortrait}, sol::Timeseries; idxs = nothing, encoding::Symbol = :time, vector_field::Bool = true, at = nothing)
    a = SolutionAdapter(sol)
    axes = _axis_idxs(idxs)
    descs = axes === nothing ? _default_projection(a) : SymbolDescriptor[resolve_idx(a, i) for i in axes]
    values = encoding === :time ? nothing : encoding === :speed ? speed_values(a) : encoding === :direction ? direction_values(a, first(descs)) :
        throw(ArgumentError("`encoding` is :time, :speed or :direction; got :$encoding"))
    i = at === nothing ? nothing : frame_at(a, cursor_for(a, at))
    at === nothing || i !== nothing || throw(ArgumentError("the solution does not cover the time $at"))
    k = something(i, frame_count(a))
    marks = phase_marks(descs, i === nothing ? () : ((a, i, Makie.to_color(:orange)),))
    field = vector_field ? arrow_field(a, descs, k, run_times(a)[k]) : NO_FIELD
    return phase_curve(a, descs; values, categorical = encoding === :direction), marks, field
end
