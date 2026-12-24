# The workspace as plain data: everything a user can arrange in a view, so it can be written as code,
# carried over to the next page load, and opened again.

const MAX_PLOTS = 4
const LAYOUTS = (:single, :stack, :grid, :main_strip)
const LAYOUT_LABELS = (; single = "Single", stack = "Stacked", grid = "Two columns", main_strip = "Strip below")

"""
    ItemSpec(item; label = "", color = nothing, visible = true, plots = nothing)

How an item is shown when a view opens. `item` is the id of a run (`:A`, `:B`, ...) or the number of an
ensemble member, which is then pinned. `color` is a palette slot or `"#rrggbb"` (`nothing`: automatic),
`plots` lists the plots that draw the item (`nothing`: all), and `label` renames a saved run.
"""
struct ItemSpec
    item::Union{Symbol, Int}
    label::String
    color::Union{Nothing, Int, String}
    visible::Bool
    plots::Union{Nothing, Vector{Int}}
end
function ItemSpec(item::Union{Symbol, AbstractString, Integer}; label::AbstractString = "", color = nothing, visible::Bool = true, plots = nothing)
    item isa Integer && item < 1 && throw(ArgumentError("member numbers start at 1, got $item"))
    ap = ItemAppearance(; color = something(color, 1), visible, plots)      # checks the values
    return ItemSpec(item isa Integer ? Int(item) : Symbol(item), String(label), color === nothing ? nothing : ap.color, visible, ap.plots)
end
Base.:(==)(a::ItemSpec, b::ItemSpec) = all(f -> isequal(getfield(a, f), getfield(b, f)), fieldnames(ItemSpec))
Base.hash(s::ItemSpec, h::UInt) = foldr(hash, (getfield(s, f) for f in fieldnames(ItemSpec)); init = hash(ItemSpec, h))
function Base.show(io::IO, s::ItemSpec)
    d = ItemSpec(s.item)
    kws = ["$f = $(repr(getfield(s, f)))" for f in fieldnames(ItemSpec) if f !== :item && !isequal(getfield(s, f), getfield(d, f))]
    return print(io, _type_code(ItemSpec), "(", repr(s.item), isempty(kws) ? "" : "; ", join(kws, ", "), ")")
end

# How code names a type after `using` its package: with the module when it is not exported.
_type_code(T::Type) = (m = parentmodule(T); n = nameof(T); Base.isexported(m, n) ? string(n) : "$m.$n")

"""
    WorkspaceSpec(plots; layout, links, own, items, conditions, active, expression, cursor, selection)

What a view shows, as plain data. [`inspect`](@ref) takes the same keywords.

- `plots`: 1 to $MAX_PLOTS plot specs.
- `layout`: `:single`, `:stack` (one column), `:grid` (two columns) or `:main_strip` (the last plot is a lower
  strip over the full width). Default: a strip when the last plot is a time series, otherwise a grid.
  Narrow views always use one column.
- `own`: plots with their own time or selection, such as `[2 => (; cursor = 1.5)]`. They are not linked in that
  respect.
- `links`: the link rules of every plot. Default: linked, except for what `own` lists.
- `items`: [`ItemSpec`](@ref)s for items that are not shown in the default way, and for pinned members.
- `conditions`: how time plots draw ensemble conditions, such as `[2 => :mean]`.
- `active`: id of the run that encodings, parameters and exports refer to. Default: the first.
- `expression`: the derived expression.
- `cursor`: the time shown. Default: the first frame, or the newest one of a live run.
- `selection`: what is selected.
"""
struct WorkspaceSpec
    plots::Vector{AbstractPlotSpec}
    layout::Symbol
    links::Vector{Vector{AbstractLinkRule}}
    own::Vector{Pair{Int, NamedTuple}}
    items::Vector{ItemSpec}
    conditions::Vector{Pair{Int, Symbol}}
    active::Union{Nothing, Symbol}
    expression::String
    cursor::Union{Nothing, Float64}
    selection::Union{Nothing, AbstractSelection}
end
function WorkspaceSpec(
        plots::AbstractVector; layout::Union{Nothing, Symbol} = nothing, links = nothing, own = (), items = (), conditions = (),
        active::Union{Nothing, Symbol} = nothing, expression::AbstractString = "", cursor::Union{Nothing, Real} = nothing,
        selection::Union{Nothing, AbstractSelection} = nothing,
    )
    all(p -> p isa AbstractPlotSpec, plots) || throw(ArgumentError("plots must be plot specs such as PhaseSpec(); got $(join(unique(typeof.(plots)), ", "))"))
    n = length(plots)
    1 <= n <= MAX_PLOTS || throw(ArgumentError("a workspace has 1 to $MAX_PLOTS plots, got $n"))
    layout = something(layout, _auto_layout(plots))
    layout in layout_options(n) || throw(ArgumentError("layout for $n plot(s) must be one of $(join((":$l" for l in layout_options(n)), ", ")); got :$layout"))
    own = sort!(Pair{Int, NamedTuple}[Int(k) => _check_own(k, v, n) for (k, v) in own]; by = first)
    links = something(links, default_links.(plots))
    length(links) == n || throw(ArgumentError("links need one entry per plot: got $(length(links)) for $n plots"))
    links = [collect(AbstractLinkRule, l) for l in links]
    for (k, v) in own
        haskey(v, :cursor) && filter!(r -> !(r isa ShareCursor), links[k])
        haskey(v, :selection) && filter!(r -> !(r isa ShareSelection), links[k])
    end
    items = collect(ItemSpec, items)
    allunique(s.item for s in items) || throw(ArgumentError("items are listed twice: $(join((s.item for s in items), ", "))"))
    for s in items
        s.plots === nothing || all(k -> 1 <= k <= n, s.plots) || throw(ArgumentError("$s: there are $n plot(s)"))
    end
    conditions = sort!(Pair{Int, Symbol}[Int(k) => Symbol(m) for (k, m) in conditions]; by = first)
    cursor === nothing || isfinite(cursor) || throw(ArgumentError("cursor must be a finite time, got $cursor"))
    return WorkspaceSpec(collect(AbstractPlotSpec, plots), layout, links, own, items, conditions, active, String(expression), cursor === nothing ? nothing : Float64(cursor), selection)
end
Base.:(==)(a::WorkspaceSpec, b::WorkspaceSpec) = all(f -> isequal(getfield(a, f), getfield(b, f)), fieldnames(WorkspaceSpec))
Base.hash(w::WorkspaceSpec, h::UInt) = foldr(hash, (getfield(w, f) for f in fieldnames(WorkspaceSpec)); init = hash(WorkspaceSpec, h))
Base.show(io::IO, w::WorkspaceSpec) = print(io, _call_code(_type_code(WorkspaceSpec), "", ["plots" => _vector_code(w.plots); _workspace_keywords(w)]; positional = true))

function _check_own(k, v, n)
    1 <= k <= n || throw(ArgumentError("own: there is no plot $k"))
    v isa NamedTuple && issubset(keys(v), (:cursor, :selection)) || throw(ArgumentError("own: plot $k needs (; cursor = t) and/or (; selection = s), got $v"))
    haskey(v, :selection) && !(v.selection isa AbstractSelection) && throw(ArgumentError("own: $(v.selection) is not a selection"))
    return haskey(v, :cursor) ? merge(v, (; cursor = Float64(v.cursor))) : v
end

"""
    WorkspaceSpec(w::WorkspaceSpec; kwargs...)

A copy of `w` with some fields changed. Plots of other types start with the layout and links of their own.
"""
function WorkspaceSpec(w::WorkspaceSpec; kwargs...)
    now = (; (f => getfield(w, f) for f in fieldnames(WorkspaceSpec) if f !== :plots)...)
    kw = (; kwargs...)
    plots = get(kw, :plots, w.plots)
    # other plots: the layout and what was given per plot no longer apply
    typeof.(plots) == typeof.(w.plots) || (now = Base.structdiff(now, (; layout = 0, links = 0, own = 0)))
    return WorkspaceSpec(plots; now..., Base.structdiff(kw, (; plots = 0))...)
end

layout_options(n::Integer) = n == 1 ? (:single,) : (:stack, :grid, :main_strip)
_auto_layout(plots) = length(plots) <= 1 ? :single : last(plots) isa TimeseriesSpec ? :main_strip : :grid

"""
    default_workspace(adapter) -> WorkspaceSpec

The plots a run opens with: its main plot, and the time series below when there is something else to
show. Domain packages add a method for their adapter.
"""
function default_workspace(a::AbstractRunAdapter)
    main = findfirst(S -> !(S in (TimeseriesSpec, StepSizeSpec)) && plot_availability(S, a).ok, plot_kinds(a))
    plots = AbstractPlotSpec[]
    main === nothing || push!(plots, plot_kinds(a)[main]())
    TimeseriesSpec in plot_kinds(a) && plot_availability(TimeseriesSpec, a).ok && push!(plots, TimeseriesSpec())
    isempty(plots) && throw(ArgumentError("no plot type can show $(nameof(typeof(a))): $(join(("$(plot_label(S)) $(plot_availability(S, a).reason)" for S in plot_kinds(a)), "; "))"))
    return WorkspaceSpec(plots)
end

# --- as code --------------------------------------------------------------------------------

_vector_code(xs) = "[" * join(repr.(xs), ", ") * "]"
_own_code(v::NamedTuple) = "(; " * join(("$k = $(repr(x))" for (k, x) in pairs(v)), ", ") * ")"

# Keywords that differ from what the plots alone would give.
function _workspace_keywords(w::WorkspaceSpec)
    d = WorkspaceSpec(w.plots; w.own)
    out = Pair{String, String}[]
    w.layout === d.layout || push!(out, "layout" => repr(w.layout))
    w.links == d.links || push!(out, "links" => "[" * join(_vector_code.(w.links), ", ") * "]")
    isempty(w.own) || push!(out, "own" => "[" * join(("$k => $(_own_code(v))" for (k, v) in w.own), ", ") * "]")
    isempty(w.items) || push!(out, "items" => _vector_code(w.items))
    isempty(w.conditions) || push!(out, "conditions" => _vector_code(w.conditions))
    for f in (:active, :cursor, :selection)
        getfield(w, f) === nothing || push!(out, String(f) => repr(getfield(w, f)))
    end
    isempty(w.expression) || push!(out, "expression" => repr(w.expression))
    return out
end

# `f(input; k = v, ...)`, on several lines when it is long.
function _call_code(f::AbstractString, input::AbstractString, kws; positional::Bool = false)
    args = ["$k = $v" for (k, v) in kws]
    positional && (input = last(kws[1]); args = args[2:end])
    one = "$f($input" * (isempty(args) ? "" : "; " * join(args, ", ")) * ")"
    length(one) <= 100 && return one
    return "$f(\n    $input;\n" * join(("    $a,\n" for a in args)) * ")"
end
