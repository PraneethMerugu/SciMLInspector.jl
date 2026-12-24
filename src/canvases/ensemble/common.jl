# Shared by the plots of an ensemble: metrics, member and condition labels, selection rings, and the
# life cycle of their Makie blocks.

"""
    EnsembleBlocks

The Makie blocks and plots of an ensemble canvas, and its colorbar settings.
"""
struct EnsembleBlocks
    grid::Base.RefValue{Any}
    blocks::Vector{Any}
    plots::Dict{Symbol, Any}
    cb_limits::Observable{Any}
    cb_colormap::Observable{Any}
    cb_ticks::Observable{Any}
    cb_label::Observable{Any}
    xticks::Observable{Any}
end
EnsembleBlocks() = EnsembleBlocks(
    Ref{Any}(nothing), Any[], Dict{Symbol, Any}(), Observable{Any}((0.0f0, 1.0f0)), Observable{Any}(:viridis),
    Observable{Any}(Makie.automatic), Observable{Any}(""), Observable{Any}(Makie.automatic),
)

"""
    AbstractEnsembleCanvas

Canvas of an [`EnsembleAdapter`](@ref) with the field `fig::EnsembleBlocks`. A subtype adds
`setup!(canvas, plot)` (resolve the spec), `build!(canvas, plot)` (create the blocks),
`update!(canvas, plot)` (draw the current state) and optionally `cursor_moved!(canvas, plot)`.
"""
abstract type AbstractEnsembleCanvas <: AbstractDomainCanvas end

setup!(::AbstractEnsembleCanvas, ::PlotState) = nothing
accepts_overlays(::AbstractEnsembleCanvas) = true
cursor_moved!(c::AbstractEnsembleCanvas, ps::PlotState) = redraw!(c, ps)
canvas_axes(c::AbstractEnsembleCanvas) = Any[b for b in c.fig.blocks]
available_encodings(::AbstractEnsembleCanvas, ::AbstractRunAdapter) = EncodingSpec[EncodingSpec(:none, "None")]
apply_encoding!(::AbstractEnsembleCanvas, ::PlotState, ::EncodingSpec) = nothing
accepts_selection(::AbstractEnsembleCanvas, sel) = sel isa Union{MemberSelection, ConditionSelection}

function mount_canvas!(c::AbstractEnsembleCanvas, slot, ps::PlotState)
    ps.session.adapter isa EnsembleAdapter || throw(ArgumentError("$(nameof(typeof(c))) needs an ensemble (got $(nameof(typeof(ps.session.adapter))))"))
    c.fig.grid[] = Makie.GridLayout(slot)
    setup!(c, ps)
    rebuild!(c, ps)
    track!(ps, on(_ -> (uses_cursor(c) && cursor_moved!(c, ps); nothing), ps.cursor))
    track!(ps, on(_ -> redraw!(c, ps), ps.selection))
    track!(ps, on(_ -> redraw!(c, ps), ps.session.items_version))     # pins
    track!(ps, on(_ -> rebuild!(c, ps), ps.session.theme))
    return c
end

function rebuild!(c::AbstractEnsembleCanvas, ps::PlotState)
    foreach(_delete_block!, c.fig.blocks)
    empty!(c.fig.blocks)
    empty!(c.fig.plots)
    Makie.trim!(c.fig.grid[])
    build!(c, ps)
    foreach(b -> style_axis!(b, ps.session.theme[]), c.fig.blocks)
    redraw!(c, ps)
    return nothing
end

function _delete_block!(b)
    try
        delete!(b)
    catch e
        e isa InterruptException && rethrow()
        @debug "deleting a plot block failed" exception = e
    end
    return nothing
end

# Draw, and show what went wrong in the plot settings instead of failing.
function redraw!(c::AbstractEnsembleCanvas, ps::PlotState)
    isempty(c.fig.blocks) && return nothing
    try
        update!(c, ps)
    catch e
        e isa InterruptException && rethrow()
        ps.message[] = short_error(e)
    end
    return nothing
end

# --- members ------------------------------------------------------------------------------

"""
    selected_member(selection, adapter) -> Union{Nothing, Int}

The member a selection stands for: itself, or the first successful member of a condition.
"""
selected_member(::AbstractSelection, ::AbstractRunAdapter) = nothing
selected_member(s::MemberSelection, a::EnsembleAdapter) = 1 <= s.member <= member_count(a) ? s.member : nothing
selected_member(s::ConditionSelection, a::EnsembleAdapter) = 1 <= s.condition <= length(a.conditions) ? _representative(a, a.conditions[s.condition]) : nothing
selected_member(ps::PlotState) = selected_member(ps.selection[], ps.session.adapter)

_representative(a::EnsembleAdapter, cg::ConditionGroup) = cg.members[something(findfirst(i -> a.ok[i], cg.members), 1)]

# (member, color) of every pinned member this plot shows.
_pins(ps::PlotState) = [(it.item.provenance.source.member, makie_color(item_color(ps.session.appearances[item_id(it)], ps.session.theme[]))) for it in overlay_items(ps) if it isa PinnedItem]

_cond_label(a::EnsembleAdapter, i::Integer) = a.conditions[a.member_condition[i]].label
_member_label(a::EnsembleAdapter, i::Integer) = "#$i · " * _cond_label(a, i) * (a.ok[i] ? "" : " · failed")

const COLORED_CONDITIONS = 4   # more conditions are drawn in one neutral color

function _condition_color(a::EnsembleAdapter, k::Integer, t::InspectorTheme)
    return length(a.conditions) in 2:COLORED_CONDITIONS ? series_color(t, k) : makie_color(t.muted)
end

# Colors of the conditions in the item list: those of the time plot, or, where that draws all in one color, of the
# metric in the first parameter map.
function condition_swatches(st::SessionState)
    a, th = st.adapter::EnsembleAdapter, st.theme[]
    plain = Makie.RGBAf[_condition_color(a, k, th) for k in eachindex(a.conditions)]
    i = findfirst(ps -> ps.canvas isa ParameterMapCanvas && ps.canvas.metric !== nothing, st.plots)
    (i === nothing || length(a.conditions) <= COLORED_CONDITIONS) && return plain
    values = try
        metric_values(st.plots[i].canvas.metric, st.plots[i])
    catch e
        e isa InterruptException && rethrow()
        return plain
    end
    lims, colors = _finite_extrema(values[a.ok]), Makie.to_colormap(:viridis)
    return map(a.conditions, plain) do cg, other
        ok = [k for k in cg.members if a.ok[k] && isfinite(values[k])]
        isempty(ok) ? other : Makie.RGBAf(Makie.interpolated_getindex(colors, _nanmean(values[ok]), lims))
    end
end

# --- metric -------------------------------------------------------------------------------

"""
    Metric(value, reduce)

What an ensemble plot colors or places members by: a `SymbolDescriptor`, a `CompiledExpr`, `:expr` (the
expression of the session) or `:retcode_ok`, and how a series becomes one number.
"""
mutable struct Metric
    value::Any
    reduce::Symbol
end

function Metric(ps::PlotState, name::Union{Symbol, String}, reduce::Symbol)
    a = ps.session.adapter::EnsembleAdapter
    m = Metric(name === :auto ? _default_metric(a) : name in (:expr, :retcode_ok) ? name : _named_metric(a, name), a.summary ? :final : reduce)
    metric_values(m, ps)          # fails here when it cannot be shown
    return m
end
_named_metric(a::EnsembleAdapter, expr::String) = compile_symbolic_expr(a, expr)
function _named_metric(a::EnsembleAdapter, name::Symbol)
    c = metric_candidates(a)
    i = findfirst(d -> d.name === name, c)
    i === nothing && throw(ArgumentError("unknown metric `$name`; available: $(join((d.name for d in c), ", "))"))
    return c[i]
end
metric_name(m::Metric) = m.value isa SymbolDescriptor ? m.value.name : m.value isa CompiledExpr ? m.value.source : m.value

# First candidate whose final value differs between successful members (a conserved
# quantity such as the mean of a diffusing field makes an uninformative default).
# Variation must also be visible against the largest magnitude among the candidates, so that
# round-off (e.g. the minimum of a decaying field, ~1e-16 to 1e-12) is not picked as a signal.
function _default_metric(a::EnsembleAdapter)
    cands = metric_candidates(a)
    isempty(cands) && return :retcode_ok
    finals = Tuple{SymbolDescriptor, Vector{Float64}}[]
    for d in cands
        v = attempt(() -> member_metric(a, d, :final, 1)[a.ok], nothing, "the final value of $(d.label)")
        v === nothing && continue
        push!(finals, (d, v))
    end
    scale = maximum((maximum(abs, filter(isfinite, v); init = 0.0) for (_, v) in finals); init = 0.0)
    for (d, v) in finals
        length(v) >= 2 && _varies(v) || continue
        fin = filter(isfinite, v)
        (maximum(fin) - minimum(fin)) > 1.0e-6 * scale && return d
    end
    return first(cands)
end

function _metric_object(m::Metric, st::SessionState)
    m.value === :expr || return m.value
    st.compiled_expr === nothing && throw(SafeExprError("Set a scalar expression first (Expression → Eval)"))
    return st.compiled_expr
end

function _metric_base_label(m::Metric, st::SessionState)
    m.value === :retcode_ok && return "retcode ok (1/0)"
    m.value === :expr && return st.compiled_expr === nothing ? "expression" : st.compiled_expr.source
    return m.value isa CompiledExpr ? m.value.source : m.value.label
end

function _metric_label(m::Metric, ps::PlotState)
    a = ps.session.adapter::EnsembleAdapter
    base = _metric_base_label(m, ps.session)
    (a.summary || m.value === :retcode_ok || (m.value isa SymbolDescriptor && m.value.kind === :parameter)) && return base
    m.reduce === :cursor && return "$base @ $(time_label(a))=$(_fmt(current_time(ps)))"
    return "$base ($(Dict(REDUCE_OPTIONS)[m.reduce]))"
end

"""
    metric_values(metric, plot) -> Vector{Float64}

One value per member.
"""
metric_values(m::Metric, ps::PlotState) = member_metric(ps.session.adapter, _metric_object(m, ps.session), m.reduce, current_frame(ps))

"""
    AbstractMetricCanvas

Ensemble canvas with a field `metric::Metric`.
"""
abstract type AbstractMetricCanvas <: AbstractEnsembleCanvas end

uses_cursor(c::AbstractMetricCanvas) = c.metric !== nothing && c.metric.reduce === :cursor

function setup!(c::AbstractMetricCanvas, ps::PlotState)
    c.metric = Metric(ps, c.spec.metric, c.spec.reduce)
    track!(ps, on(_ -> _expression_changed!(c, ps), ps.session.expr_version))
    return nothing
end

function _expression_changed!(c::AbstractMetricCanvas, ps::PlotState)
    c.metric.value === :expr || return nothing
    if ps.session.compiled_expr === nothing
        c.metric.value = _default_metric(ps.session.adapter)
        ps.message[] = "Expression cleared: metric reset to $(_metric_base_label(c.metric, ps.session))"
        view_changed!(ps)
    end
    redraw!(c, ps)
    return nothing
end

"""
    set_plot_option!(plot; metric, reduce, x, y, with)

Change the settings of an ensemble plot; the sidebar uses the same entry point. `metric` is what a
`Metric` can hold, or a symbol name; `x` and `y` belong to a parameter map and `with` to a
comparison. A metric that cannot be evaluated throws and leaves the plot unchanged.
"""
function set_plot_option!(ps::PlotState; metric = nothing, reduce = nothing, kwargs...)
    c = ps.canvas
    c isa AbstractMetricCanvas || throw(ArgumentError("$(plot_label(ps.kind)) has no metric settings"))
    new = Metric(metric === nothing ? c.metric.value : metric isa Symbol && !(metric in (:expr, :retcode_ok)) ? _named_metric(ps.session.adapter, metric) : metric, reduce === nothing ? c.metric.reduce : _check_reduce(reduce))
    metric_values(new, ps)
    isempty(kwargs) || set_own_option!(c, ps; kwargs...)
    c.metric = new
    ps.message[] = ""
    redraw!(c, ps)
    view_changed!(ps)
    return nothing
end
set_own_option!(c::AbstractMetricCanvas, ::PlotState; kwargs...) = throw(ArgumentError("$(nameof(typeof(c))) has no option $(join(keys(kwargs), ", "))"))

# The displayed metric and the return code of the selected member (or of the condition's shown one).
function selection_note(c::AbstractMetricCanvas, ps::PlotState, sel::Union{MemberSelection, ConditionSelection})
    a = ps.session.adapter::EnsembleAdapter
    i = selected_member(sel, a)
    i === nothing && return ""
    return (sel isa ConditionSelection ? "showing #$i · " : "") * "$(_metric_label(c.metric, ps)) = $(_fmt(metric_values(c.metric, ps)[i])) · $(_outcome(a, i))"
end
_outcome(a::EnsembleAdapter, i::Integer) = a.members[i] isa SolutionAdapter ? string(Symbol(a.members[i].sol.retcode)) : (a.ok[i] ? "ok" : "failed")

# Title suffix that makes non-finite and failed members explicit instead of silently dropped.
function _metric_notes(a::EnsembleAdapter, metric::Vector{Float64}, m::Metric)
    notes = String[]
    nf = count(k -> a.ok[k] && !isfinite(metric[k]), eachindex(metric))
    nf > 0 && push!(notes, "$nf member(s) non-finite ($(join(unique(string.(metric[[k for k in eachindex(metric) if a.ok[k] && !isfinite(metric[k])]])), "/"))), hollow")
    nfail = count(!, a.ok)
    if nfail > 0
        push!(notes, "$nfail failed (×)" * (m.reduce === :final ? ", value at failure time" : ""))
    end
    return isempty(notes) ? "" : "\n" * join(notes, " · ")
end

# y-limits from successful members' finite values (15% padding: rings fit), so a diverging failed member
# cannot flatten everything else; `nothing` when there is nothing finite to scale to.
function _ok_limits(vals)
    f = [Float64(v) for v in vals if isfinite(v)]
    isempty(f) && return nothing
    lo, hi = extrema(f)
    pad = hi > lo ? 0.15 * (hi - lo) : max(abs(lo) * 0.05, 1.0e-9)
    return (lo - pad, hi + pad)
end

# Spreads members that share a position (replicates of one condition), always the same way, and says whether
# there were any. Only along the axes named by `along`: a metric must stay at its value.
function _spread_ties!(xs::Vector{Float64}, ys::Vector{Float64}; along::Tuple{Bool, Bool}, frac = 0.035)
    fx, fy = filter(isfinite, xs), filter(isfinite, ys)
    (isempty(fx) || isempty(fy) || !any(along)) && return false
    rx = max(maximum(fx) - minimum(fx), abs(fx[1]) * 0.1, 1.0e-9) * frac
    ry = max(maximum(fy) - minimum(fy), abs(fy[1]) * 0.1, 1.0e-9) * frac
    groups = Dict{Tuple{Float64, Float64}, Vector{Int}}()
    for k in eachindex(xs)
        (isfinite(xs[k]) && isfinite(ys[k])) || continue
        push!(get!(groups, (xs[k], ys[k]), Int[]), k)
    end
    spread = false
    for idx in values(groups)
        m = length(idx)
        m > 1 || continue
        spread = true
        for (q, k) in enumerate(idx)
            θ = 2π * 0.6180339887 * q
            r = sqrt(q / m)
            along[1] && (xs[k] += rx * r * cos(θ))
            along[2] && (ys[k] += ry * r * sin(θ))
        end
    end
    return spread
end

_pts(xs, ys) = Makie.Point2f[Makie.Point2f(_f32(x), _f32(y)) for (x, y) in zip(xs, ys)]
# The points to draw a curve of `_member_curve` with.
_thinned(xs, ys, kind::Symbol; maxn::Integer = MAX_PLOT_POINTS) =
    [_path_point(Makie.Point2f, (xs, ys), i) for i in (kind === :phase ? path_indices((xs, ys); maxn = 6maxn) : series_indices(ys; maxn))]
_nonempty(p::Vector{Makie.Point2f}) = isempty(p) ? [Makie.Point2f(NaN32, NaN32)] : p

# --- selection and pins -------------------------------------------------------------------

function _ring_plots!(c::AbstractEnsembleCanvas, ax, t::InspectorTheme)
    p = c.fig.plots
    # one plot per pin color slot would grow with the pins; hollow markers take one color per point
    p[:pins] = Makie.scatter!(ax, copy(_NAN_LINE); marker = _RING_MARKER, markersize = 26, color = [Makie.RGBAf(0, 0, 0, 0)])
    p[:selected] = Makie.scatter!(ax, copy(_NAN_LINE); marker = :circle, markersize = 22, color = (:white, 0.0), strokecolor = pick_color(t), strokewidth = 3)
    return nothing
end

# A ring as a filled shape: outer circle, and an inner one in the other direction.
const _RING_MARKER = Makie.BezierPath(
    [
        Makie.MoveTo(0.5, 0.0), Makie.EllipticalArc(Makie.Point2(0.0, 0.0), 0.5, 0.5, 0.0, 0.0, 2π), Makie.ClosePath(),
        Makie.MoveTo(0.4, 0.0), Makie.EllipticalArc(Makie.Point2(0.0, 0.0), 0.4, 0.4, 0.0, 0.0, -2π), Makie.ClosePath(),
    ]
)

function _push_rings!(c::AbstractEnsembleCanvas, ps::PlotState, xs, ys)
    at(i) = Makie.Point2f(_f32(xs[i]), _f32(ys[i]))
    i, pins = selected_member(ps), _pins(ps)
    push_plot!(c.fig.plots[:selected], i === nothing ? copy(_NAN_LINE) : [at(i)])
    push_plot!(c.fig.plots[:pins], isempty(pins) ? copy(_NAN_LINE) : [at(j) for (j, _) in pins]; color = isempty(pins) ? [Makie.RGBAf(0, 0, 0, 0)] : Makie.RGBAf[col for (_, col) in pins])
    return nothing
end

# The member drawn nearest to a click, within 6 % of the axis size.
function _nearest_member(c::AbstractEnsembleCanvas, ps::PlotState, pos)
    lims = c.fig.blocks[1].finallimits[]
    w, h = max(Float64(lims.widths[1]), 1.0e-12), max(Float64(lims.widths[2]), 1.0e-12)
    best, member = Inf, 0
    for (i, (x, y)) in enumerate(c.points)
        (isfinite(x) && isfinite(y)) || continue
        d = hypot((x - pos[1]) / w, (y - pos[2]) / h)
        d < best && (best = d; member = i)
    end
    return member == 0 || best > 0.06 ? NoSelection() : MemberSelection(ps.session.active_item[], member)
end

# --- shapes of member plots ---------------------------------------------------------------

_hm_args(z::AbstractMatrix) = (Float32.(1:size(z, 1)), Float32.(1:size(z, 2)), z)

function _field_slice2d(u::AbstractArray)
    ndims(u) == 2 && return Float32.(u)
    ndims(u) >= 3 && return Float32.(u[:, :, cld(size(u, 3), 2)])
    return reshape(Float32.(u), :, 1)
end

function _member_curve(m::SolutionAdapter, kind::Symbol)
    if kind === :phase
        s = filter(d -> d.kind === :state, inspectable_symbols(m))
        xs, ys = symbol_series(m, s[1]), symbol_series(m, s[2])
        return xs, ys, s[1].label, s[2].label
    elseif kind === :field1d
        return nothing
    end
    s = first(filter(d -> d.kind in (:state, :observed, :derived), inspectable_symbols(m)))
    return Float64.(run_times(m)), symbol_series(m, s), time_label(m), s.label
end
