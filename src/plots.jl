# The plots of a session: mounting them into its one figure, adding, removing and arranging them.
# The headers of the plots are DOM elements laid over the figure (see page/plot_ui.jl), so both sides use the same
# grid: these constants are the CSS padding, gap and header height.

const FIGURE_PADDING = 8
const PLOT_GAP = 10
const PLOT_HEADER = 32
const HEADER_CONTROLS = 365     # width of the controls in a header
const LEGEND_LINE = 18      # one line of a legend that does not fit into the header
const MAX_LEGEND_LINES = 3
const NARROW_WIDTH = 620   # below this figure width every layout has one column

"""
    mount_workspace!(state, spec::WorkspaceSpec; size) -> state

Bring a new session into the state `spec` describes and mount its plots in a new figure.
"""
function mount_workspace!(st::SessionState, w::WorkspaceSpec; size::Tuple{Integer, Integer} = (760, 640))
    _open_items!(st, w)
    if !isempty(w.expression)
        apply_expression!(st, w.expression)
        isempty(st.expr_error[]) || throw(ArgumentError("expression $(repr(w.expression)): $(st.expr_error[])"))
    end
    w.cursor === nothing || go_to_time!(st, w.cursor)
    w.selection === nothing || select!(st, w.selection)
    st.opened = w
    st.figure = Makie.Figure(; size, backgroundcolor = makie_color(st.theme[].surface), figure_padding = FIGURE_PADDING)
    st.min_height = size[2]
    st.narrow = size[1] < NARROW_WIDTH
    _mount_plots!(st, w)
    refresh_selection!(st)
    refresh_status!(st)            # the items may have made another run the active one
    track!(st, on(t -> (st.figure.scene.backgroundcolor[] = makie_color(t.surface); nothing), st.theme))
    track!(
        st, on(st.figure.scene.viewport) do v
            narrow = v.widths[1] < NARROW_WIDTH
            narrow == st.narrow && return foreach(_fit_legend!, st.plots)
            st.narrow = narrow
            length(st.plots) > 1 && run_ui_task!(() -> arrange!(st), st)
            nothing
        end
    )
    return st
end

function _mount_plots!(st::SessionState, w::WorkspaceSpec)
    for p in w.plots
        _check_available(typeof(p), st.adapter)
    end
    st.layout = w.layout
    # all slots exist before the first plot is mounted: canvases may ask how many plots there are
    append!(st.plots, [PlotState(st, p, l) for (p, l) in zip(w.plots, w.links)])
    for (k, v) in w.own
        ps = st.plots[k]
        haskey(v, :cursor) && (ps.cursor.val = last(_snap_time(st, v.cursor)))
        haskey(v, :selection) && (ps.selection.val = v.selection)
    end
    _place_plots!(st)
    foreach(_mount!, st.plots)
    st.plots_version[] += 1
    return nothing
end

# Pins, labels, appearances, condition modes and the active run.
function _open_items!(st::SessionState, w::WorkspaceSpec)
    for s in w.items
        id = s.item isa Int ? item_id(pin!(st, s.item)) : item_id(find_item(st, s.item))
        isempty(s.label) || rename_item!(st, id, s.label)
        st.appearances[id] = ItemAppearance(; color = something(s.color, st.appearances[id].color), s.visible, s.plots)
    end
    foreach(((k, m),) -> set_condition_mode!(st, k, m), w.conditions)
    w.active === nothing || activate_item!(st, w.active)
    return nothing
end

"""
    reset_plots!(state)

Go back to the plots, layout and links the view was opened with. Items, time and selection stay.
"""
function reset_plots!(st::SessionState)
    w = st.opened
    w === nothing && return nothing
    foreach(_unmount!, st.plots)
    empty!(st.plots)
    for (id, ap) in st.appearances
        k = findfirst(s -> s.item === id || (s.item isa Int && Symbol("pin-", s.item) === id), w.items)
        st.appearances[id] = ItemAppearance(; ap.color, ap.visible, plots = k === nothing ? nothing : w.items[k].plots)
    end
    st.selected_plot.val = 1
    _mount_plots!(st, w)
    st.items_version[] += 1
    return nothing
end

function _check_available(S::Type{<:AbstractPlotSpec}, a::AbstractRunAdapter)
    av = plot_availability(S, a)
    av.ok || throw(ArgumentError("$(plot_label(S)) $(av.reason)"))
    return nothing
end

# Mount a plot whose slot is in place.
function _mount!(ps::PlotState)
    st = ps.session
    has_link(ps, ShareSelection) && (ps.selection.val = translate_selection(ShareSelection(), ps.canvas, st.selection[]))
    track!(ps, on(c -> (has_link(ps, ShareCursor) && (ps.cursor[] = c); nothing), st.cursor))
    track!(ps, on(s -> (has_link(ps, ShareSelection) && (ps.selection[] = translate_selection(ShareSelection(), ps.canvas, s)); nothing), st.selection))
    mount_canvas!(ps.canvas, ps.slot[1, 1], ps)
    track!(ps, on(_ -> view_changed!(ps), ps.encoding; priority = -10))
    # "set an expression first" is resolved by a successful Eval
    track!(
        ps, on(st.expr_version; priority = -10) do _
            st.compiled_expr !== nothing && occursin("Expression → Eval", ps.message[]) && (ps.message[] = "")
            nothing
        end
    )
    return ps
end

function _unmount!(ps::PlotState)
    close_plot!(ps)
    foreach(_delete_block!, canvas_axes(ps.canvas))
    ps.slot === nothing || Makie.GridLayoutBase.remove_from_gridlayout!(ps.slot.layoutobservables.gridcontent[])
    ps.slot = nothing
    return nothing
end

"""
    arrange!(state)

Put every plot into its cell of the current layout, and tell the page the size and cells.
"""
function arrange!(st::SessionState)
    _place_plots!(st)
    st.plots_version[] += 1
    return nothing
end

function _place_plots!(st::SessionState)
    cells, weights, least = layout_cells(st.layout, length(st.plots); st.narrow)
    g = st.figure.layout
    for (ps, c) in zip(st.plots, cells)
        # the padding reserves room for the header; `Outside` keeps labels inside the plot's own cell
        ps.slot === nothing && (ps.slot = Makie.GridLayout(; alignmode = _plot_padding(ps)))
        g[c.rows, c.cols] = ps.slot
    end
    Makie.trim!(g)
    foreach(((r, w),) -> Makie.rowsize!(g, r, Makie.Auto(false, w)), enumerate(weights))
    foreach(c -> Makie.colsize!(g, c, Makie.Auto(false, 1.0)), 1:maximum(c -> last(c.cols), cells))
    Makie.rowgap!(g, PLOT_GAP)
    Makie.colgap!(g, PLOT_GAP)
    # tall enough for every row at its share of the height
    total = sum(weights)
    h = max(st.min_height, ceil(Int, maximum(least .* total ./ weights)))
    _resize_figure!(st, h)
    return nothing
end

# The size of a figure that no page shows yet.
function _size_figure!(st::SessionState, w::Int, h::Int)
    st.min_height = h
    narrow = 0 < w < NARROW_WIDTH
    changed = w > 0 && narrow != st.narrow && length(st.plots) > 1
    w > 0 && (st.narrow = narrow; resize!(st.figure.scene, w, st.figure_height[]))
    changed ? arrange!(st) : _place_plots!(st)
    return nothing
end

_header_height(ps::PlotState) = PLOT_HEADER + LEGEND_LINE * ps.legend_lines[]
_plot_padding(ps::PlotState) = Makie.Outside(10, 10, 8, (ps.session.static ? 0 : _header_height(ps)) + 8)

# A legend stays in the header while there is room beside its controls, else it gets lines of its own above the
# plot. Page and figure must agree on the height, so the lines are counted here, from the width of the font.
function _fit_legend!(ps::PlotState)
    (ps.slot === nothing || ps.session.static) && return nothing
    n = _legend_lines([text for (_, text, _) in legend_items(ps.canvas, ps)], _plot_width(ps))
    n == ps.legend_lines[] && return nothing
    ps.legend_lines[] = n
    ps.slot.alignmode[] = _plot_padding(ps)
    Makie.GridLayoutBase.update!(ps.slot)          # the layout does not listen to it
    return nothing
end

function _plot_width(ps::PlotState)
    st = ps.session
    cells, _, _ = layout_cells(st.layout, length(st.plots); st.narrow)
    n, c = maximum(c -> last(c.cols), cells), cells[plot_index(ps)]
    column = (st.figure.scene.viewport[].widths[1] - 2 * FIGURE_PADDING - (n - 1) * PLOT_GAP) / n
    return column * length(c.cols) + PLOT_GAP * (length(c.cols) - 1)
end

function _legend_lines(texts, width::Real)
    isempty(texts) && return 0
    entry(t) = 7.4 * textwidth(t) + 24           # 12 px monospace, the swatch and the gap
    sum(entry, texts) <= width - HEADER_CONTROLS && return 0
    n, x = 1, 0.0
    for w in entry.(texts)
        x > 0 && x + w > width - 14 && ((n, x) = (n + 1, 0.0))
        x += w
    end
    return min(n, MAX_LEGEND_LINES)
end

function _resize_figure!(st::SessionState, h::Int)
    st.figure_height[] == h && return nothing
    st.figure_height[] = h
    # a page resizes the figure to its container; without one (snapshots) this does it
    w = Int(st.figure.scene.viewport[].widths[1])
    resize!(st.figure.scene, w, h)
    return nothing
end

"""
    add_plot!(state, spec::AbstractPlotSpec; links = default links) -> PlotState

Add a plot (at most $MAX_PLOTS). Next to a time strip it goes before the strip.
"""
function add_plot!(st::SessionState, spec::AbstractPlotSpec; links = default_links(spec))
    n = length(st.plots)
    n < MAX_PLOTS || throw(ArgumentError("a workspace has at most $MAX_PLOTS plots"))
    _check_available(typeof(spec), st.adapter)
    ps = PlotState(st, spec, links)
    k = st.layout === :main_strip ? n : n + 1
    layout = st.layout
    insert!(st.plots, k, ps)
    n == 1 && (st.layout = _auto_layout([p.kind() for p in st.plots]))
    appearances = copy(st.appearances)
    _renumber_items!(st, j -> j >= k ? j + 1 : j)      # before mounting: canvases ask which items they draw
    try
        _place_plots!(st)
        _mount!(ps)
    catch
        deleteat!(st.plots, k)
        _unmount!(ps)
        merge!(st.appearances, appearances)
        st.layout = layout
        arrange!(st)
        rethrow()
    end
    st.selected_plot.val = k
    arrange!(st)
    return ps
end

"""
    remove_plot!(state, k)

Remove the plot in slot `k`; the last one stays.
"""
function remove_plot!(st::SessionState, k::Integer)
    checkbounds(st.plots, k)
    length(st.plots) > 1 || throw(ArgumentError("a workspace needs at least one plot"))
    ps = st.plots[k]
    deleteat!(st.plots, k)
    _unmount!(ps)
    _renumber_items!(st, j -> j == k ? nothing : j > k ? j - 1 : j)
    st.selected_plot.val = clamp(st.selected_plot[] > k ? st.selected_plot[] - 1 : st.selected_plot[], 1, length(st.plots))
    length(st.plots) == 1 && (st.layout = :single)
    arrange!(st)
    return nothing
end

"""
    replace_plot!(state, k, spec) -> PlotState

Show something else in slot `k`. The links that still apply stay as they are.
"""
function replace_plot!(st::SessionState, k::Integer, spec::AbstractPlotSpec)
    checkbounds(st.plots, k)
    _check_available(typeof(spec), st.adapter)
    old = st.plots[k]
    keep = filter(r -> !(r isa SelectionAsSeries), old.links[])
    links = [keep; filter(r -> r isa SelectionAsSeries, default_links(spec))]
    ps = PlotState(st, spec, links)
    has_link(ps, ShareCursor) || (ps.cursor.val = old.cursor[])
    has_link(ps, ShareSelection) || (ps.selection.val = old.selection[])
    st.plots[k] = ps
    try
        _place_plots!(st)          # the new slot goes on top; the old plot is deleted once this one works
        _mount!(ps)
    catch
        st.plots[k] = old
        _unmount!(ps)
        arrange!(st)
        rethrow()
    end
    _unmount!(old)
    arrange!(st)
    return ps
end

# Item restrictions name plot slots: follow the plots when these move.
function _renumber_items!(st::SessionState, f)
    for (id, ap) in st.appearances
        ap.plots === nothing && continue
        st.appearances[id] = ItemAppearance(; ap.color, ap.visible, plots = Int[j for j in map(f, ap.plots) if j !== nothing])
    end
    return nothing
end

"""
    set_item_plots!(state, id, slots)

Draw an item only in the plots of `slots` (`nothing`: in all). The active item is drawn in every plot.
"""
function set_item_plots!(st::SessionState, id::Symbol, slots)
    find_item(st, id)
    ap = st.appearances[id]
    st.appearances[id] = ItemAppearance(; ap.color, ap.visible, plots = slots)
    st.items_version[] += 1
    st.data_version[] += 1
    return nothing
end

"""
    set_layout!(state, layout::Symbol)
"""
function set_layout!(st::SessionState, layout::Symbol)
    opts = layout_options(length(st.plots))
    layout in opts || throw(ArgumentError("layout for $(length(st.plots)) plot(s) must be one of $(join((":$l" for l in opts), ", ")); got :$layout"))
    st.layout = layout
    arrange!(st)
    return nothing
end

"""
    plot_spec(plot) -> AbstractPlotSpec

The current settings of a plot as plain data.
"""
plot_spec(ps::PlotState) = canvas_spec(ps.canvas, ps)
"""
    workspace_spec(state; ids = nothing) -> WorkspaceSpec

The current arrangement as plain data. A saved run that is being edited counts as the run it came from. With
`ids`, new names by item, every item keeps its own place under its new name.
"""
function workspace_spec(st::SessionState; ids = nothing)
    first_item, c = first(st.items), st.cursor[]
    kept = ids === nothing ? filter(it -> !is_trial(st, item_id(it)), st.items) : st.items
    named(id) = ids === nothing ? base_id(st, id) : get(ids, id, id)
    active, selection = named(st.active_item[]), _renamed(st.selection[], named)
    return WorkspaceSpec(
        plot_spec.(st.plots); st.layout, links = [ps.links[] for ps in st.plots],
        own = [k => v for (k, v) in enumerate(_own_state.(st.plots, named)) if !isempty(v)],
        items = filter(!isnothing, [_item_spec(st, it, k, named(item_id(it))) for (k, it) in enumerate(kept)]),
        conditions = sort!(collect(st.condition_modes); by = first),
        active = active === item_id(default_item(run_adapter(first_item))) ? nothing : active,
        expression = st.compiled_expr === nothing ? "" : st.compiled_expr.source,
        cursor = is_following(st) || c == cursor_at(run_adapter(first_item), 1) ? nothing : cursor_time(c),
        selection = selection == default_selection(first_item) ? nothing : selection,
    )
end

function _own_state(ps::PlotState, named)
    out, t = (;), cursor_time(ps.cursor[])
    has_link(ps, ShareCursor) || t === nothing || (out = merge(out, (; cursor = t)))
    has_link(ps, ShareSelection) || (out = merge(out, (; selection = _renamed(ps.selection[], named))))
    return out
end
_renamed(s::AbstractSelection, named) = (id = selection_item(s); id === nothing ? s : retarget(s, named(id)))
_renamed(s::StatePoint, named) = StatePoint(named(s.item), s.t)

# `nothing` for an item that looks the way it would by default.
function _item_spec(st::SessionState, it::AbstractItem, k::Integer, id::Symbol)
    ap = st.appearances[item_id(it)]
    it isa PinnedItem && return ItemSpec(it.item.provenance.source.member; ap.color, ap.visible, ap.plots)
    s = ItemSpec(id; label = it isa Union{SolutionItem, LiveBranchItem} && !(it.label in (string(id), string(item_id(it)))) ? it.label : "", color = ap.color == _session_appearance(k).color ? nothing : ap.color, ap.visible, ap.plots)
    return s == ItemSpec(id) ? nothing : s
end
