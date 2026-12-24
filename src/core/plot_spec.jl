# Plot specs: which plots a workspace has and how they are set up. Specs are plain data that name
# quantities by symbol, so `repr(spec)` is Julia code that rebuilds them. The mounted counterpart of a
# spec is a canvas.

"""
    AbstractPlotSpec

One plot of a workspace, as plain data. A plot type needs a keyword constructor with defaults for
every field, `plot_id`, [`plot_label`](@ref), [`plot_availability`](@ref) and
[`make_canvas`](@ref); its canvas needs [`canvas_spec`](@ref). Offer it for a run type with
[`plot_kinds`](@ref).
"""
abstract type AbstractPlotSpec end

Base.:(==)(a::S, b::S) where {S <: AbstractPlotSpec} = all(f -> isequal(getfield(a, f), getfield(b, f)), fieldnames(S))
Base.hash(s::AbstractPlotSpec, h::UInt) = foldr(hash, (getfield(s, f) for f in fieldnames(typeof(s))); init = hash(typeof(s), h))

# Only what differs from the defaults, so the code stays short.
function Base.show(io::IO, s::S) where {S <: AbstractPlotSpec}
    d = S()
    kws = ["$f = $(_field_code(getfield(s, f)))" for f in fieldnames(S) if !isequal(getfield(s, f), getfield(d, f))]
    return print(io, _type_code(S), "(", isempty(kws) ? "" : "; ", join(kws, ", "), ")")
end

_field_code(v) = repr(v)
_field_code(v::Vector) = "[" * join(repr.(v), ", ") * "]"

"""
    PhaseSpec(; idxs = nothing, encoding = :auto, vector_field = true)

Phase portrait. `idxs` is a tuple of two or three axes, as in SciML's plots: names (`(:x, :z)`), symbolic
variables, state indices (`(1, 3)`), `0` for time, or expression strings (`("x + y", :z)`). By default they
are chosen from the run. `encoding` is the color of the curve: `:auto` (time, or one color per run as soon as
several are shown), `:time`, `:speed`, `:direction` or `:expr`.
"""
struct PhaseSpec <: AbstractPlotSpec
    idxs::Union{Nothing, Tuple}
    encoding::Symbol
    vector_field::Bool
end
PhaseSpec(; idxs = nothing, encoding::Symbol = :auto, vector_field::Bool = true) = PhaseSpec(_axis_idxs(idxs), encoding, vector_field)

"""
    TimeseriesSpec(; idxs = nothing, encoding = :raw)

Quantities against time. `idxs` is one of them or a vector, as in SciML's plots: names (`[:x, :y]`), symbolic
variables, state indices or expression strings (`"x + y"`). By default they are chosen from the run; an empty
vector leaves only the series of a selected site. For an ensemble the first one is drawn for its members or conditions.
"""
struct TimeseriesSpec <: AbstractPlotSpec
    idxs::Union{Nothing, Vector{Union{Symbol, Int, String}}}
    encoding::Symbol
end
TimeseriesSpec(; idxs = nothing, encoding::Symbol = :raw) = TimeseriesSpec(_series_idxs(idxs), encoding)

"""
    StepSizeSpec()

The size of the solver's steps against time, with events and rejected attempts: where a problem is stiff the steps are
small. See `step_sizes` for when the steps are known.
"""
struct StepSizeSpec <: AbstractPlotSpec end

const RANGE_MODES = (:auto, :frame, :fixed_t0, :global)

"""
    FieldSliceSpec(; encoding = :value, range = :auto, axis = 3, index = 0, diverging = false)

A 2-D field, or the slice `index` along `axis` of a 3-D field (`0`: the middle one). `range` is the
color range: `:global` (the whole run), `:frame` (the current frame), `:fixed_t0` (the first one), or `:auto`, which
is the whole run for a saved run and the current frame for a live one. `diverging = true` centers the colors on zero,
for fields with both signs.
"""
struct FieldSliceSpec <: AbstractPlotSpec
    encoding::Symbol
    range::Symbol
    axis::Int
    index::Int
    diverging::Bool
    function FieldSliceSpec(; encoding::Symbol = :value, range::Symbol = :auto, axis::Integer = 3, index::Integer = 0, diverging::Bool = false)
        range in RANGE_MODES || throw(ArgumentError("range must be :auto, :frame, :fixed_t0 or :global; got :$range"))
        axis in 1:3 || throw(ArgumentError("axis must be 1, 2 or 3; got $axis"))
        index >= 0 || throw(ArgumentError("index must not be negative; got $index"))
        return new(encoding, range, axis, index, diverging)
    end
end

"""
    KymographSpec(; encoding = :value, diverging = false)

A 1-D field as an image of position against time. `diverging = true` centers the colors on zero.
"""
Base.@kwdef struct KymographSpec <: AbstractPlotSpec
    encoding::Symbol = :value
    diverging::Bool = false
end

"""
    SummarySpec(; encoding = :value)

Bars for the scalar metrics of a summary run.
"""
Base.@kwdef struct SummarySpec <: AbstractPlotSpec
    encoding::Symbol = :value
end

const REDUCE_OPTIONS = ((:final, "final value"), (:cursor, "at cursor"), (:max, "max over t"), (:min, "min over t"), (:mean, "mean over t"))
_check_reduce(r::Symbol) = any(o -> o[1] === r, REDUCE_OPTIONS) ? r : throw(ArgumentError("reduce must be one of $(join((":$(o[1])" for o in REDUCE_OPTIONS), ", ")); got :$r"))

"""
    ParameterMapSpec(; x = :auto, y = :auto, metric = :auto, reduce = :final)

Ensemble members placed by two swept quantities and colored by a metric. `x` and `y` are the name of a
swept quantity, `:member` or `:metric`. `metric` is a symbol of the run, an expression string,
`:expr` (the expression of the session) or `:retcode_ok`. `reduce` turns a series into one number:
`:final`, `:cursor`, `:max`, `:min` or `:mean`.
"""
struct ParameterMapSpec <: AbstractPlotSpec
    x::Symbol
    y::Symbol
    metric::Union{Symbol, String}
    reduce::Symbol
end
ParameterMapSpec(; x = :auto, y = :auto, metric = :auto, reduce::Symbol = :final) = ParameterMapSpec(Symbol(x), Symbol(y), metric, _check_reduce(reduce))

"""
    DistributionSpec(; metric = :auto, reduce = :final)

The metric of every ensemble member by condition, with the condition mean ± std. `metric` and `reduce`
are those of [`ParameterMapSpec`](@ref).
"""
struct DistributionSpec <: AbstractPlotSpec
    metric::Union{Symbol, String}
    reduce::Symbol
end
DistributionSpec(; metric = :auto, reduce::Symbol = :final) = DistributionSpec(metric, _check_reduce(reduce))

"""
    ThumbnailSpec()

One miniature per ensemble condition at the time cursor.
"""
struct ThumbnailSpec <: AbstractPlotSpec end

"""
    CompareSpec(; with = :previous, metric = :auto, reduce = :final)

The selected ensemble member next to another one: the `:previous` selection, or the id of a pinned item.
"""
struct CompareSpec <: AbstractPlotSpec
    with::Symbol
    metric::Union{Symbol, String}
    reduce::Symbol
end
CompareSpec(; with = :previous, metric = :auto, reduce::Symbol = :final) = CompareSpec(Symbol(with), metric, _check_reduce(reduce))

"""
    plot_id(::Type{<:AbstractPlotSpec}) -> Symbol

Short name used in the UI's element roles.
"""
plot_id(::Type{S}) where {S <: AbstractPlotSpec} = Symbol(lowercase(replace(String(nameof(S)), r"Spec$" => "")))
plot_id(::Type{FieldSliceSpec}) = :field
plot_id(::Type{ParameterMapSpec}) = :map
plot_id(::Type{ThumbnailSpec}) = :thumbnails

"""
    plot_label(::Type{<:AbstractPlotSpec}) -> String

Menu name of a plot type.
"""
plot_label(::Type{S}) where {S <: AbstractPlotSpec} = replace(String(nameof(S)), r"Spec$" => "")
plot_label(::Type{PhaseSpec}) = "Phase portrait"
plot_label(::Type{TimeseriesSpec}) = "Time series"
plot_label(::Type{FieldSliceSpec}) = "Field"
plot_label(::Type{StepSizeSpec}) = "Step size"
plot_label(::Type{ParameterMapSpec}) = "Parameter map"
plot_label(::Type{ThumbnailSpec}) = "Thumbnails"

"""
    plot_kinds(adapter) -> Vector{Type}

Plot types the menus list for a run, whether or not they are available ([`plot_availability`](@ref)
gives the reason).
"""
plot_kinds(::AbstractRunAdapter) = Type{<:AbstractPlotSpec}[PhaseSpec, TimeseriesSpec, FieldSliceSpec, KymographSpec]
plot_kinds(a::Union{SolutionAdapter, IntegratorAdapter}) = [invoke(plot_kinds, Tuple{AbstractRunAdapter}, a); StepSizeSpec]
plot_kinds(::SummaryRunAdapter) = Type{<:AbstractPlotSpec}[SummarySpec]
plot_kinds(::EnsembleAdapter) = Type{<:AbstractPlotSpec}[ParameterMapSpec, TimeseriesSpec, DistributionSpec, CompareSpec, ThumbnailSpec]

"""
    plot_availability(::Type{<:AbstractPlotSpec}, adapter) -> Availability

Whether this plot can show the run, or the reason why not.
"""
plot_availability(::Type{<:AbstractPlotSpec}, ::AbstractRunAdapter) = unavailable("does not show this type of run")
plot_availability(::Type{PhaseSpec}, a::AbstractRunAdapter) =
    count(d -> d.kind in (:state, :observed), inspectable_symbols(a)) >= 2 ? available() : unavailable("needs at least two scalar states")
plot_availability(::Type{TimeseriesSpec}, a::AbstractRunAdapter) = isempty(default_series(a)) ? unavailable("needs a scalar series") : available()
plot_availability(::Type{FieldSliceSpec}, a::AbstractRunAdapter) = _field_dims(a) >= 2 ? available() : unavailable("needs a 2-D or 3-D field")
plot_availability(::Type{KymographSpec}, a::AbstractRunAdapter) = _field_dims(a) == 1 ? available() : unavailable("needs a 1-D field")
plot_availability(::Type{StepSizeSpec}, a::Union{SolutionAdapter, IntegratorAdapter}) =
    (k = step_sizes(a).known; k.ok ? available() : unavailable("is not known: $(k.reason)"))
_field_dims(a::AbstractRunAdapter) = is_field(a) ? ndims(state_at(a, 1)) : 0

for S in (:PhaseSpec, :FieldSliceSpec, :KymographSpec)
    @eval plot_availability(::Type{$S}, ::EnsembleAdapter) = unavailable("shows one run, not an ensemble")
    @eval plot_availability(::Type{$S}, ::SummaryRunAdapter) = unavailable("needs a time axis")
end
plot_availability(::Type{<:Union{ParameterMapSpec, DistributionSpec, CompareSpec}}, ::EnsembleAdapter) = available()
plot_availability(::Type{ThumbnailSpec}, a::EnsembleAdapter) = _needs_trajectories(a)
plot_availability(::Type{TimeseriesSpec}, a::EnsembleAdapter) = _needs_trajectories(a)
_needs_trajectories(a::EnsembleAdapter) = a.summary ? unavailable("needs trajectories; this ensemble only has summary values") : available()

plot_availability(::Type{TimeseriesSpec}, ::SummaryRunAdapter) = unavailable("needs a time axis")
plot_availability(::Type{SummarySpec}, ::SummaryRunAdapter) = available()

"""
    make_canvas(spec, adapter) -> AbstractDomainCanvas

A fresh canvas for `spec`, not mounted yet. Called once per plot and browser session.
"""
function make_canvas end

"""
    canvas_spec(canvas, plot::PlotState) -> AbstractPlotSpec

The spec that rebuilds a mounted canvas with its current settings.
"""
function canvas_spec end

# --- links ----------------------------------------------------------------------------------

"""
    AbstractLinkRule

What a plot shares with the workspace. A plot without a rule keeps its own value. Methods:
`link_availability` and, for rules about selections, `translate_selection`.
"""
abstract type AbstractLinkRule end

"""
    ShareCursor()

The plot shows the shared time, and a click on its time axis moves the clock. Without it the plot stays
at its own time.
"""
struct ShareCursor <: AbstractLinkRule end

"""
    ShareSelection()

The plot marks what is selected anywhere, and a click in it selects for the whole workspace. Without it
the plot has its own selection.
"""
struct ShareSelection <: AbstractLinkRule end

"""
    SelectionAsSeries()

A time plot also draws the series of what is selected, such as a field site.
"""
struct SelectionAsSeries <: AbstractLinkRule end

"""
    link_availability(rule, canvas) -> Availability

Whether the link can have an effect on this plot, or the reason why not.
"""
link_availability(::AbstractLinkRule, ::AbstractDomainCanvas) = available()
link_availability(::ShareCursor, c::AbstractDomainCanvas) = uses_cursor(c) ? available() : unavailable("does not depend on time")
link_availability(::SelectionAsSeries, ::AbstractDomainCanvas) = unavailable("only for time series")

"""
    translate_selection(rule, canvas, selection) -> AbstractSelection

What a plot shows for a selection that may come from another plot. The default is the selection itself.
"""
translate_selection(::AbstractLinkRule, ::AbstractDomainCanvas, sel::AbstractSelection) = sel

default_links(::AbstractPlotSpec) = AbstractLinkRule[ShareCursor(), ShareSelection()]
default_links(::TimeseriesSpec) = AbstractLinkRule[ShareCursor(), ShareSelection(), SelectionAsSeries()]

"""
    PlotCell(rows, cols)

Where a plot sits in the grid of the figure.
"""
struct PlotCell
    rows::UnitRange{Int}
    cols::UnitRange{Int}
end

# Cells of the plots, the relative row heights, and the least height of each row in px.
function layout_cells(layout::Symbol, n::Integer; narrow::Bool = false)
    strip = layout === :main_strip
    if narrow || layout in (:single, :stack) || n == 1 || (strip && n == 2)
        low = n == 2 ? 0.3 : 0.45
        w = [strip && k == n && n > 1 ? low : 0.7 for k in 1:n]
        return [PlotCell(k:k, 1:1) for k in 1:n], w, [x < 0.5 ? 180 : n == 1 ? 0 : 300 for x in w]
    end
    m = strip ? n - 1 : n
    rows = cld(m, 2)
    cells = [PlotCell(fldmod1(k, 2)[1] .+ (0:0), k == m && isodd(m) ? (1:2) : (mod1(k, 2) .+ (0:0))) for k in 1:m]
    strip && push!(cells, PlotCell((rows + 1):(rows + 1), 1:2))
    w = [fill(0.7, rows); fill(0.45, strip)]
    return cells, w, [x < 0.5 ? 180 : 300 for x in w]
end
