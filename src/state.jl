# Per-session reactive state (invariant 1: one `SessionState` + one `Figure` per browser
# session) and the safe encoding switch (invariant 3).

"""
    RenderFrameBox{T}(data, version)

Concrete wrapper for dynamic plot payloads (invariant 2). Canvases keep an
`Observable{RenderFrameBox{T}}` with concrete `T` and push it into their plots atomically, so
Makie's ComputePipeline never sees `Observable{Any}` data edges or transiently mismatched
lengths.
"""
struct RenderFrameBox{T}
    data::T
    version::Int
end

const PICK_SLOT = 5   # palette slot of what is selected
const PICK_HINT = "Click a plot to inspect"
const PICK_HINT_3D = "3-D view: drag to rotate. Clicks inspect 2-D projections only (Axes in the plot settings)."

"""
    PlotState

One mounted plot of a session: its `canvas`, encoding with derived-channel caches, click tool, links
(`AbstractLinkRule`), and the cursor and selection it shows. While a plot is linked these follow
the session; otherwise they are its own. Listeners registered with `track!(plot, obs)` are removed when
the plot is. Session-wide state (runs, theme, expression) is in `plot.session`.
"""
mutable struct PlotState{S}
    const session::S
    const kind::Type{<:AbstractPlotSpec}
    const canvas::AbstractDomainCanvas
    const links::Observable{Vector{AbstractLinkRule}}
    const encoding::Observable{EncodingSpec}
    const channels::Dict{Symbol, Any}
    const tool::Observable{AbstractClickTool}
    const cursor::Observable{AbstractCursor}
    const selection::Observable{AbstractSelection}
    const message::Observable{String}    # a rejected setting, shown in the plot settings
    const legend_lines::Observable{Int}  # lines the legend needs below the header; 0 while it fits into it
    slot::Any                            # the `GridLayout` that holds the plot's Makie blocks
    observers::Vector{Any}
    ui_observers::Vector{Any}            # listeners of the sidebar controls, replaced when these are rebuilt
    const closed::Threads.Atomic{Bool}
end

"""
    SessionState

All mutable UI state of one browser session: the runs (`items`, `active_item`, their
`appearances`), the adapter of the active item, theme, shared `cursor` and `selection`, the mounted
`plots`, the ad-hoc expression, and status strings. The cursor is a position on the clock; every run
finds its own frame for it. `items_version` counts changes of the item list, `plots_version` changes of
the plot list or layout, and `view_version` changes of what a plot shows. Every listener is registered
in `observers` and removed by `close_state!`.
"""
mutable struct SessionState
    adapter::AbstractRunAdapter
    theme::Observable{InspectorTheme}
    cursor::Observable{AbstractCursor}
    data_version::Observable{Int}
    expr_text::Observable{String}
    expr_status::Observable{String}
    expr_error::Observable{String}
    compiled_expr::Union{Nothing, CompiledExpr}
    expr_version::Observable{Int}
    selection::Observable{AbstractSelection}
    members_seen::Vector{Int}             # ensemble members selected last, newest last (two at most)
    selection_text::Observable{String}
    selection_status::Observable{Symbol}  # `:none`, or the `Resolution` status at the cursor
    status_text::Observable{String}
    diagnostics::Observable{Vector{DiagnosticItem}}
    on_click::Any  # `nothing` or `(plot, click::Click) -> nothing`, set by LiveController
    ui_lock::ReentrantLock  # serializes `run_ui_task!` work of this session
    observers::Vector{Any}
    closed::Threads.Atomic{Bool}
    items::Vector{AbstractItem}
    active_item::Observable{Symbol}
    appearances::Dict{Symbol, ItemAppearance}
    trials::Dict{Symbol, Any}            # saved runs that are being edited: base item => `Trial`
    condition_modes::Dict{Int, Symbol}   # how time plots draw an ensemble condition, where chosen
    items_version::Observable{Int}
    figure::Any                          # `nothing` until `mount_workspace!`
    plots::Vector{PlotState{SessionState}}
    layout::Symbol
    min_height::Int
    figure_height::Observable{Int}
    narrow::Bool
    selected_plot::Observable{Int}       # slot whose settings the sidebar shows
    plots_version::Observable{Int}
    view_version::Observable{Int}
    opened::Union{Nothing, WorkspaceSpec}   # what the view was asked to show, for `reset_plots!`
    items_made::Int                      # ids are not used again after a run was removed
    static::Bool                         # drawn for an image: no page lays headers over the figure
end

function SessionState(adapter::AbstractRunAdapter; theme = :dark)
    # a live run is shown at its newest frame until the user moves the clock
    cursor = adapter isa IntegratorAdapter ? _newest_cursor(adapter) : cursor_at(adapter, 1)
    first_item = default_item(adapter)
    st = SessionState(
        adapter,
        Observable(InspectorTheme(theme)),
        Observable{AbstractCursor}(cursor),
        Observable(0),
        Observable(""),
        Observable(""),
        Observable(""),
        nothing,
        Observable(0),
        Observable{AbstractSelection}(default_selection(first_item)),
        Int[],
        Observable(PICK_HINT),
        Observable(:none),
        Observable(""),
        Observable(DiagnosticItem[]),
        nothing,
        ReentrantLock(),
        Any[],
        Threads.Atomic{Bool}(false),
        AbstractItem[first_item],
        Observable(item_id(first_item)),
        Dict{Symbol, ItemAppearance}(item_id(first_item) => _session_appearance(1)),
        Dict{Symbol, Any}(),
        Dict{Int, Symbol}(),
        Observable(0),
        nothing,
        PlotState{SessionState}[],
        :single,
        0,
        Observable(0),
        false,
        Observable(1),
        Observable(0),
        Observable(0),
        nothing,
        1,
        false,
    )
    refresh_status!(st)
    refresh_selection!(st)
    # after the canvases have redrawn (default priority 0), so the readout matches the plot
    for o in (st.cursor, st.data_version, st.selection, st.expr_version, st.view_version, st.selected_plot, st.plots_version)
        push!(st.observers, on(_ -> (refresh_selection!(st); nothing), o; priority = -10))
    end
    _note_member!(st, st.selection[])
    push!(st.observers, on(s -> (_note_member!(st, s); nothing), st.selection))
    obs = onany((_, _, _) -> refresh_status!(st), st.cursor, st.data_version, st.selection)
    push!(st.observers, obs...)
    return st
end

# Remember the members selected last, so a comparison opened later knows them.
function _note_member!(st::SessionState, s::AbstractSelection)
    i = selected_member(s, st.adapter)
    i === nothing && return nothing
    push!(filter!(!=(i), st.members_seen), i)
    length(st.members_seen) > 2 && popfirst!(st.members_seen)
    return nothing
end

function PlotState(st::SessionState, spec::AbstractPlotSpec, links = default_links(spec))
    return PlotState{SessionState}(
        st, typeof(spec), make_canvas(spec, st.adapter),
        Observable(collect(AbstractLinkRule, links)),
        Observable(EncodingSpec(:none, "None")), Dict{Symbol, Any}(),
        Observable{AbstractClickTool}(InspectTool()),
        Observable{AbstractCursor}(st.cursor[]), Observable{AbstractSelection}(st.selection[]),
        Observable(""), Observable(0), nothing, Any[], Any[], Threads.Atomic{Bool}(false),
    )
end

"""
    plot_index(plot) -> Int

The slot of a plot in its session (0 once it was removed).
"""
plot_index(ps::PlotState) = something(findfirst(p -> p === ps, ps.session.plots), 0)

"""
    view_changed!(plot)

Say that the settings of a plot changed, so the readout, the legend and exports can follow.
"""
view_changed!(ps::PlotState) = (ps.session.view_version[] += 1; nothing)

"""
    default_selection(item) -> AbstractSelection

What is selected when a session opens: nothing, or the first member of an ensemble.
"""
default_selection(::AbstractItem) = NoSelection()
default_selection(it::EnsembleItemGroup) = MemberSelection(it.id, 1)

# Items take palette slots after the first two, which the default series of small models use.
# Palette slots for runs. The first two variables of a time plot use slots 1 and 2, the selection PICK_SLOT, so
# runs take the others first.
const RUN_SLOTS = (3, 6, 4, 8, 7, 1, 2)
_session_appearance(k::Integer) = ItemAppearance(; color = RUN_SLOTS[mod1(k, length(RUN_SLOTS))])

"""
    find_item(state, id) -> AbstractItem

The session's item `id`; throws an `ArgumentError` when there is none.
"""
function find_item(st::SessionState, id::Symbol)
    i = findfirst(it -> item_id(it) === id, st.items)
    i === nothing && throw(ArgumentError("no item `$id`; items: $(join(item_id.(st.items), ", "))"))
    return st.items[i]
end

"""
    active_item(state) -> AbstractItem

The item the plots, parameters and exports refer to; `state.adapter` is its run.
"""
active_item(st::SessionState) = find_item(st, st.active_item[])

"""
    is_visible(state_or_plot, id) -> Bool

Whether an item is drawn. The active item always is. For a plot, `ItemAppearance.plots` counts too.
"""
is_visible(st::SessionState, id::Symbol) = id === st.active_item[] || st.appearances[id].visible
function is_visible(ps::PlotState, id::Symbol)
    id === ps.session.active_item[] && return true
    slots = ps.session.appearances[id].plots
    return is_visible(ps.session, id) && (slots === nothing || plot_index(ps) in slots)
end

"""
    overlay_items(state_or_plot) -> Vector{AbstractItem}

Visible items other than the active one. Canvases draw them in their item color behind the
active run.
"""
overlay_items(st::SessionState) = AbstractItem[it for it in st.items if item_id(it) !== st.active_item[] && is_visible(st, item_id(it))]
overlay_items(ps::PlotState) = AbstractItem[it for it in ps.session.items if item_id(it) !== ps.session.active_item[] && is_visible(ps, item_id(it))]

"""
    activate_item!(state, id) -> item

Make `id` the active item. Computed encoding channels belong to the previous run and are
dropped; the canvases rebuild them on the `data_version` change the caller publishes next.
"""
function activate_item!(st::SessionState, id::Symbol)
    it = find_item(st, id)
    st.adapter = run_adapter(it)
    st.active_item[] = id
    for o in [st; st.plots]                               # redrawn with the `data_version` change
        o isa PlotState && empty!(o.channels)
        sel = retarget(o.selection[], id)
        sel === o.selection[] || (o.selection.val = sel)
    end
    st.items_version[] += 1
    return it
end

"""
    activate_run!(state, id)

Make a saved run the one that encodings, parameters, diagnostics and exports refer to, and redraw. Live
runs are steered with [`steer!`](@ref) instead.
"""
function activate_run!(st::SessionState, id::Symbol)
    find_item(st, id) isa AbstractItemGroup && return nothing
    id === st.active_item[] && return nothing
    activate_item!(st, id)
    st.data_version[] += 1
    return nothing
end

# Runs drawn together must mean the same by every name.
function _check_same_quantities(adapters)
    sig(a) = (is_field(a) ? size(state_at(a, 1)) : (), Set((d.name, d.kind) for d in inspectable_symbols(a)))
    s1 = sig(first(adapters))
    for (k, a) in enumerate(adapters)
        s = sig(a)
        s == s1 && continue
        why = s[1] != s1[1] ? "field size $(s[1]) instead of $(s1[1])" : "different quantities: $(join(sort!([string(first(x)) for x in symdiff(s[2], s1[2])]), ", "))"
        throw(ArgumentError("run $(_run_id(k)) cannot be shown together with run A ($why); inspect them separately"))
    end
    return nothing
end

function add_item!(st::SessionState, it::AbstractItem)
    _place_item!(st, it)
    st.items_version[] += 1
    return it
end

# At the end of the list, in the first free color. Nobody is told yet.
function _place_item!(st::SessionState, it::AbstractItem)
    any(x -> item_id(x) === item_id(it), st.items) && throw(ArgumentError("item `$(item_id(it))` exists already"))
    used = [ap.color for ap in values(st.appearances)]
    push!(st.items, it)
    st.items_made = max(st.items_made + 1, count(x -> !is_trial(st, item_id(x)), st.items))
    k = findfirst(c -> !(c in used), RUN_SLOTS)
    st.appearances[item_id(it)] = k === nothing ? _session_appearance(length(st.items)) : ItemAppearance(; color = RUN_SLOTS[k])
    return it
end

"""
    rename_item!(state, id, label)

Give a run another name. An empty one brings back its letter. The letter stays its id, in code and in the sources of
forks.
"""
function rename_item!(st::SessionState, id::Symbol, label::AbstractString)
    i, text = findfirst(it -> item_id(it) === id, st.items), String(strip(label))
    it = find_item(st, id)
    it isa Union{SolutionItem, LiveBranchItem} || throw(ArgumentError("only runs can be renamed, not `$id`"))
    isempty(text) && (text = string(id))
    any(x -> x !== it && (item_label(x) == text || string(item_id(x)) == text), st.items) && throw(ArgumentError("another run is called $text"))
    it isa LiveBranchItem ? (it.label = text) : (st.items[i] = SolutionItem(id, text, it.adapter, it.provenance))
    has_trial(st, id) && _label_trial!(st, id)
    st.items_version[] += 1
    st.data_version[] += 1
    return nothing
end

"""
    remove_item!(state, id)

Drop a run other than the active one from the session. Its forks keep their own record of where they came from, so
they stay, and can still be exported.
"""
function remove_item!(st::SessionState, id::Symbol)
    it = find_item(st, id)
    it isa Union{SolutionItem, LiveBranchItem} || throw(ArgumentError("only runs can be removed, not `$id`"))
    id === base_id(st) && throw(ArgumentError("$(item_label(it)) is the active run: choose another one first"))
    reset_trial!(st, id)
    haskey(st.trials, id) && close(pop!(st.trials, id).resolver)
    filter!(x -> x !== it, st.items)
    delete!(st.appearances, id)
    for x in [st; st.plots]
        selection_item(x.selection[]) === id && (x.selection[] = NoSelection())
    end
    st.items_version[] += 1
    st.data_version[] += 1
    return nothing
end

# A, B, ..., Z, AA, AB, ...
_next_item_id(st::SessionState) = _run_id(max(st.items_made, count(it -> !is_trial(st, item_id(it)), st.items)) + 1)
function _run_id(k::Integer)
    s = ""
    while k > 0
        k, r = divrem(k - 1, 26)
        s = Char('A' + r) * s
    end
    return Symbol(s)
end

"""
    set_item_visible!(state, id, visible)

Show or hide an item that is not active, and redraw.
"""
function set_item_visible!(st::SessionState, id::Symbol, visible::Bool)
    find_item(st, id)
    st.appearances[id] = with_visibility(st.appearances[id], visible)
    st.items_version[] += 1
    st.data_version[] += 1
    return nothing
end

"""
    pin!(state, member) -> PinnedItem

Keep ensemble member `member` in the item list: plots draw it whatever is selected.
"""
function pin!(st::SessionState, member::Integer)
    g = active_item(st)
    g isa EnsembleItemGroup || throw(ArgumentError("only ensemble members can be pinned"))
    checkbounds(g.adapter.members, member)
    it = PinnedItem(MemberItem(item_id(g), member, g.adapter.members[member]))
    any(x -> item_id(x) === item_id(it), st.items) && return find_item(st, item_id(it))
    push!(st.items, it)
    used = [ap.color for ap in values(st.appearances)]
    st.appearances[item_id(it)] = ItemAppearance(; color = RUN_SLOTS[something(findfirst(c -> !(c in used), RUN_SLOTS), 1)])
    st.items_version[] += 1
    return it
end

"""
    unpin!(state, id)

Remove a pinned item.
"""
function unpin!(st::SessionState, id::Symbol)
    find_item(st, id) isa PinnedItem || throw(ArgumentError("`$id` is not pinned"))
    filter!(it -> item_id(it) !== id, st.items)
    delete!(st.appearances, id)
    st.items_version[] += 1
    return nothing
end

# --- shared clock ----------------------------------------------------------------------------

_newest_cursor(a::AbstractRunAdapter) = TimeCursor(run_times(a)[end]; follow_live = true)

# The clock functions take the session, or a plot: an unlinked plot has its own time.
const Clocked = Union{SessionState, PlotState}
session(st::SessionState) = st
session(ps::PlotState) = ps.session

has_link(ps::PlotState, ::Type{R}) where {R <: AbstractLinkRule} = any(r -> r isa R, ps.links[])

is_following(x::Clocked) = (c = x.cursor[]; c isa TimeCursor && c.follow_live)

"""
    item_frame(state_or_plot, item) -> Union{Nothing, Int}

The frame `item` shows at the cursor, or `nothing` when its run does not cover that time.
"""
function item_frame(x::Clocked, it::AbstractItem)
    c = x.cursor[]
    # only the steered run is followed; the others are read at the same time
    item_id(it) === session(x).active_item[] || (c isa TimeCursor && (c = TimeCursor(c.t)))
    return frame_at(run_adapter(it), c)
end

"""
    current_frame(state_or_plot) -> Int

The frame of the active run at the cursor; where the run does not cover the cursor, its nearest end
(see [`outside_note`](@ref)).
"""
current_frame(x::Clocked) = nearest_frame(session(x).adapter, x.cursor[])

function current_time(x::Clocked)
    ts = run_times(session(x).adapter)
    isempty(ts) && return 0.0
    return Float64(ts[current_frame(x)])
end

"""
    outside_note(state_or_plot) -> String

Empty while the active run covers the cursor, otherwise which times it covers.
"""
function outside_note(x::Clocked)
    c, a = x.cursor[], session(x).adapter
    (c isa NoCursor || frame_at(a, c) !== nothing) && return ""
    d = time_domain(a)
    return "$(item_label(active_item(session(x)))) covers only $(d.label) = $(_fmt(d.t0)) to $(_fmt(d.t1))"
end

"""
    set_cursor!(state_or_plot, cursor)

Move the shared clock, or the clock of a plot that is not linked to it.
"""
set_cursor!(st::SessionState, c::AbstractCursor) = (st.cursor[] = c)
set_cursor!(ps::PlotState, c::AbstractCursor) = has_link(ps, ShareCursor) ? set_cursor!(ps.session, c) : (ps.cursor[] = c)

# Set the clock without telling anyone, for callers that publish a `data_version` change next.
function _set_cursor_quietly!(st::SessionState, c::AbstractCursor)
    st.cursor.val = c
    foreach(ps -> has_link(ps, ShareCursor) && (ps.cursor.val = c), st.plots)
    return nothing
end

"""
    go_to_frame!(state, i) / go_to_time!(state_or_plot, t) -> cursor

Move the clock to frame `i` of the active run, or to time `t`. Times snap to a recorded frame
of the active run, or of another visible run when the active one does not cover `t`. Both stop
following a live run (`follow_live!` resumes it).
"""
go_to_frame!(st::SessionState, i::Integer) = set_cursor!(st, cursor_at(st.adapter, i))
"""
    go_to_time!(state_or_plot, t) -> cursor

See [`go_to_frame!`](@ref).
"""
go_to_time!(x::Clocked, t::Real) = set_cursor!(x, last(_snap_time(session(x), t)))

# (item, cursor) of the visible run that covers `t`, the active one first; past every run, the
# nearest end of the active one.
function _snap_time(st::SessionState, t::Real)
    for it in [active_item(st); overlay_items(st)]
        a = run_adapter(it)
        i = frame_at(a, cursor_for(a, t))
        i === nothing || return it, cursor_at(a, i)
    end
    a = st.adapter
    return active_item(st), cursor_at(a, nearest_frame(a, cursor_for(a, t)))
end

"""
    step_cursor!(state, n)

Move `n` frames forward or, with a negative `n`, back: of the active run, or of the visible run that covers
the cursor.
"""
function step_cursor!(st::SessionState, n::Integer)
    c = st.cursor[]
    for _ in 1:abs(n)
        c = _next_cursor(st, c, sign(n))
    end
    c == st.cursor[] || set_cursor!(st, c)
    return nothing
end

function _next_cursor(st::SessionState, c::AbstractCursor, dir::Integer)
    a = st.adapter
    if frame_at(a, c) === nothing
        i = findfirst(it -> frame_at(run_adapter(it), c) !== nothing, overlay_items(st))
        i === nothing || (a = run_adapter(overlay_items(st)[i]))
    end
    i = frame_at(a, c)
    k = i === nothing ? nearest_frame(a, c) : step_frame(a, c, dir)
    k == i || return cursor_at(a, k)
    # end of another run: continue on the active one
    return a === st.adapter ? c : cursor_at(st.adapter, nearest_frame(st.adapter, c))
end

"""
    follow_live!(state)

Move the clock to the newest frame of the steered run and keep it there while the run advances.
"""
function follow_live!(st::SessionState)
    st.adapter isa IntegratorAdapter && set_cursor!(st, _newest_cursor(st.adapter))
    return nothing
end

# --- selection -------------------------------------------------------------------------------

"""
    select!(state_or_plot, selection)

Select something ([`AbstractSelection`](@ref)); [`NoSelection`](@ref) clears. The readout and the
marks in the linked plots follow the cursor. A plot without [`ShareSelection`](@ref) selects only for
itself.
"""
function select!(st::SessionState, sel::AbstractSelection)
    id = selection_item(sel)
    id === nothing || find_item(st, id)
    st.selection[] = sel
    return nothing
end
function select!(ps::PlotState, sel::AbstractSelection)
    has_link(ps, ShareSelection) && return select!(ps.session, sel)
    id = selection_item(sel)
    id === nothing || find_item(ps.session, id)
    ps.selection[] = sel
    view_changed!(ps)
    return nothing
end

"""
    set_link!(plot, rule, on::Bool)

Link a plot to the workspace, or give it its own value. An unlinked plot keeps what it shows now; one
that followed a live run stays at the current time.
"""
function set_link!(ps::PlotState, rule::AbstractLinkRule, on::Bool)
    has_link(ps, typeof(rule)) == on && return nothing
    av = link_availability(rule, ps.canvas)
    on && !av.ok && throw(ArgumentError("$(nameof(typeof(rule))): $(av.reason)"))
    if on
        ps.links[] = push!(copy(ps.links[]), rule)
        rule isa ShareCursor && (ps.cursor[] = ps.session.cursor[])
        rule isa ShareSelection && (ps.selection[] = translate_selection(rule, ps.canvas, ps.session.selection[]))
    else
        ps.links[] = filter(r -> !(r isa typeof(rule)), ps.links[])
        c = ps.cursor[]
        rule isa ShareCursor && c isa TimeCursor && c.follow_live && (ps.cursor[] = TimeCursor(c.t))
    end
    view_changed!(ps)
    return nothing
end

"""
    refresh_selection!(state)

Read the selection again at the cursor, so the readout never shows a value from another time.
"""
function refresh_selection!(st::SessionState)
    st.closed[] && return nothing
    sel = st.selection[]
    if sel isa NoSelection
        st.selection_status[] = :none
        st.selection_text[] = _selection_hint(st)
        return nothing
    end
    status, txt = _read_selection(st, sel, st.cursor[], filter(ps -> has_link(ps, ShareSelection), st.plots))
    st.selection_status[] = status
    st.selection_text[] = txt
    return nothing
end

function _selection_hint(st::SessionState)
    k = st.selected_plot[]
    return checkbounds(Bool, st.plots, k) ? pick_hint(st.plots[k].canvas) : PICK_HINT
end

# Status and text of a selection at a cursor, with what `plots` add to it.
function _read_selection(st::SessionState, sel::AbstractSelection, c::AbstractCursor, plots)
    a = run_adapter(find_item(st, selection_item(sel)))
    return try
        r = resolve(sel, a, c)
        notes = r.status === :absent ? String[] : unique(filter(!isempty, String[selection_note(ps.canvas, ps, r.selection) for ps in plots]))
        r.status, join([_with_label(st, r.selection, selection_summary(r.selection, a, c)); notes], " · ")
    catch e
        e isa InterruptException && rethrow()
        :absent, "Selection could not be read: " * short_error(e)
    end
end

# Summaries begin with the id of the run; the page calls it by its name.
function _with_label(st::SessionState, s::AbstractSelection, text::AbstractString)
    id = selection_item(s)
    return id === nothing || !startswith(text, "$id ") ? text : item_label(find_item(st, id)) * text[(ncodeunits(string(id)) + 1):end]
end

"""
    own_values(plot) -> String

The time and the selection a plot has for itself, or an empty string when it is linked.
"""
function own_values(ps::PlotState)
    st, out = ps.session, String[]
    c = ps.cursor[]
    has_link(ps, ShareCursor) || c isa NoCursor || !uses_cursor(ps.canvas) ||
        push!(out, "stays at $(time_label(st.adapter)) = $(_fmt(cursor_time(c)))")
    if !has_link(ps, ShareSelection)
        sel = ps.selection[]
        push!(out, sel isa NoSelection ? "own selection: nothing" : "own selection: " * last(_read_selection(st, sel, c, [ps])))
    end
    return join(out, " · ")
end

"""
    refresh_status!(state)

Recompute the status line, diagnostics, and expression readout for the current frame.
"""
function refresh_status!(st::SessionState)
    st.closed[] && return nothing
    a = st.adapter
    i = current_frame(st)
    n = frame_count(a)
    tl = time_label(a)
    out = outside_note(st)
    st.status_text[] = isempty(tl) ? "1 frame" :
        isempty(out) ? "$tl = $(_fmt(current_time(st))) · frame $i/$n" :
        "$tl = $(_fmt(cursor_time(st.cursor[]))) · $out"
    items = try
        domain_diagnostics(a, i)
    catch e
        e isa InterruptException && rethrow()
        DiagnosticItem[DiagnosticItem(:error, "diagnostics", sprint(showerror, e))]
    end
    items = vcat(items, provenance_diagnostics(active_item(st)))
    append!(
        items, try
            selection_diagnostics(st.selection[], a, st.cursor[])
        catch e
            e isa InterruptException && rethrow()
            DiagnosticItem[DiagnosticItem(:error, "selection", sprint(showerror, e))]
        end
    )
    st.diagnostics[] = items
    _refresh_expr_readout!(st)
    return nothing
end

function _describe_value(v)
    if v isa AbstractArray
        isempty(v) && return "empty array"
        fv = Float64.(v)
        return "array $(join(size(v), "×")) · min $(_fmt(minimum(fv))) · max $(_fmt(maximum(fv))) · mean $(_fmt(sum(fv) / length(fv)))"
    end
    return _fmt(v)
end

# What the value of an expression does not tell by itself.
function _expr_note(a::AbstractRunAdapter, c::CompiledExpr, v)
    notes = String[]
    v isa Complex && push!(notes, "complex: use real, imag, abs or angle to draw it")
    names = [d.label for d in c.used if d.kind === :parameter]
    isempty(names) || !_had_events(a) || push!(notes, "with $(join(names, ", ")) as at the end of the run, also before an event changed it")
    return isempty(notes) ? "" : " ($(join(notes, "; ")))"
end

# A solution keeps one set of parameters, the last. Whether a callback changed them it does not say, only that there were
# callbacks (if they are known) or times saved twice.
_had_events(::AbstractRunAdapter) = false
function _had_events(a::SolutionAdapter)
    return get!(a.dense_cache, :had_events) do
        ts = a.sol.t
        _has_callbacks(a) || any(i -> ts[i] == ts[i - 1], 2:length(ts))
    end
end
function _has_callbacks(a::SolutionAdapter)
    kws = (a.resolving.kwargs, a.prob === nothing ? nothing : a.prob.kwargs)
    return any(kw -> kw !== nothing && _calls_back(get(kw, :callback, nothing)), kws)
end

_calls_back(cb) = cb !== nothing
_calls_back(cb::SciMLBase.CallbackSet) = !(isempty(cb.continuous_callbacks) && isempty(cb.discrete_callbacks))      # `solve` leaves an empty one

const _EVAL_ERR = "Evaluation error"

function _refresh_expr_readout!(st::SessionState)
    c = st.compiled_expr
    c === nothing && return nothing
    # after a rejected Eval the box holds new text while this expression stays in use
    prefix = strip(st.expr_text[]) == strip(c.source) ? "" : "Still using "
    st.expr_status[] = try
        v = evaluate_expr(st.adapter, c, current_frame(st))
        startswith(st.expr_error[], _EVAL_ERR) && (st.expr_error[] = "")
        out = outside_note(st)
        "$(prefix)$(c.source)" * (isempty(out) ? " = $(_describe_value(v))" : ": no value here, $out") * _expr_note(st.adapter, c, v)
    catch e
        e isa InterruptException && rethrow()
        msg = short_error(e)
        st.expr_error[] = startswith(msg, _EVAL_ERR) ? msg : _EVAL_ERR * ": " * msg
        ""
    end
    return nothing
end

"""
    apply_expression!(state, expr_str) -> Union{Nothing, CompiledExpr}

Compile `expr_str` against the adapter's symbols. On success it becomes the active derived
expression (readout, derived series, `:expr` encodings); on failure the structured error is
shown and the previous expression is kept. An empty string clears the expression.
"""
function apply_expression!(st::SessionState, expr_str::AbstractString)
    txt = strip(String(expr_str))
    st.expr_text[] = txt
    if isempty(txt)
        st.compiled_expr = nothing
        st.expr_status[] = ""
        st.expr_error[] = ""
        st.expr_version[] += 1
        return nothing
    end
    prev = st.compiled_expr
    c = try
        compile_symbolic_expr(st.adapter, txt)
    catch e
        e isa InterruptException && rethrow()
        _refresh_expr_readout!(st)          # marks the kept expression "Still using …"
        prev === nothing && (st.expr_status[] = "")
        st.expr_error[] = short_error(e)
        return nothing
    end
    st.compiled_expr = c
    st.expr_error[] = ""
    _refresh_expr_readout!(st)
    if !isempty(st.expr_error[])
        # it compiles but cannot be evaluated here: keep the previous expression
        err = st.expr_error[]
        st.compiled_expr = prev
        prev === nothing ? (st.expr_status[] = "") : _refresh_expr_readout!(st)
        st.expr_error[] = err
        return nothing
    end
    st.expr_version[] += 1
    return c
end

"""
    set_encoding!(plot, enc::EncodingSpec)
    set_encoding!(plot, id::Symbol)

Switch the encoding of a plot in the order required by invariant 3:

- switching *to* a computed channel: populate the channel data first, then flip
  `plot.encoding[]`;
- switching *away* from a computed channel: flip `plot.encoding[]` first, then clear the old
  channel cache.

The canvas re-renders from its `on(plot.encoding)` listener.
"""
function set_encoding!(ps::PlotState, enc::EncodingSpec)
    old = ps.encoding[]
    enc.computed && populate_channel!(ps.canvas, ps, enc)
    ps.encoding[] = enc
    old.computed && old.id !== enc.id && clear_channel!(ps.canvas, ps, old)
    return enc
end
set_encoding!(ps::PlotState, id::Symbol) = set_encoding!(ps, find_encoding(ps, id))

"""
    find_encoding(plot, id::Symbol) -> EncodingSpec

The encoding `id` among the [`available_encodings`](@ref) of a plot.
"""
function find_encoding(ps::PlotState, id::Symbol)
    encs = available_encodings(ps.canvas, ps.session.adapter)
    i = findfirst(e -> e.id === id, encs)
    i === nothing && throw(ArgumentError("unknown encoding :$id; available: $(join((":$(e.id)" for e in encs), ", "))"))
    return encs[i]
end

"""
    run_ui_task!(f, state; on_error = nothing) -> Task

Run `f()` on a new task, serialized per session by `state.ui_lock`. Browser-triggered
actions that create Makie blocks or plots (view, projection, or theme rebuilds) must not
run inside the websocket message handler: WGLMakie inserts new scenes with a blocking
`evaljs_value` round trip whose reply is only processed after the handler returns. Errors
go to `on_error(e)` (default: a warning).
"""
function run_ui_task!(f, st::SessionState; on_error = nothing)
    t = @async begin
        lock(st.ui_lock) do
            st.closed[] && return nothing
            try
                _wait_for_page(st)
                f()
            catch e
                e isa InterruptException && rethrow()
                if on_error === nothing
                    @warn "SciMLInspector UI task failed" exception = (e, catch_backtrace())
                else
                    on_error(e)
                end
            end
            return nothing
        end
    end
    return errormonitor(t)
end

# WGLMakie sends the scene once it knows the size of the page's canvas. Blocks created before that are
# lost to the browser, so wait until the figure is on screen (at once when no page shows it).
function _wait_for_page(st::SessionState)
    st.figure === nothing && return nothing
    for screen in st.figure.scene.current_screens
        screen isa WGLMakie.Screen && Makie.wait_for_display(screen)
    end
    return nothing
end

"""
    close_state!(state)

Detach every listener registered by this session. Never touches the adapter's underlying
solution data (invariant 1), so reloads and other tabs keep working.
"""
function close_state!(st::SessionState)
    Threads.atomic_cas!(st.closed, false, true) && return nothing
    foreach(off, st.observers)
    empty!(st.observers)
    close_trials!(st)
    foreach(close_plot!, st.plots)
    return nothing
end

# Detach a plot's listeners and drop its caches.
function close_plot!(ps::PlotState)
    Threads.atomic_cas!(ps.closed, false, true) && return nothing
    foreach(off, ps.observers)
    foreach(off, ps.ui_observers)
    empty!(ps.observers)
    empty!(ps.ui_observers)
    empty!(ps.channels)
    return nothing
end

"""
    track!(state_or_plot, observer) -> observer

Remove a listener, or a vector of them, together with the session or plot.
"""
track!(x::Clocked, obs) = (push!(x.observers, obs); obs)
track!(x::Clocked, obs::AbstractVector) = (append!(x.observers, obs); obs)

# Compact printing: these objects hold observer closures that capture themselves, so the
# default recursive `show` would never terminate.
Base.show(io::IO, st::SessionState) =
    print(io, "SessionState(", nameof(typeof(st.adapter)), ", item ", st.active_item[], ", ", st.cursor[], ", ", length(st.plots), " plot(s), closed=", st.closed[], ")")
Base.show(io::IO, ps::PlotState) = print(io, "PlotState(", plot_index(ps), ", ", nameof(typeof(ps.canvas)), ", encoding :", ps.encoding[].id, ")")
Base.show(io::IO, c::AbstractDomainCanvas) = print(io, nameof(typeof(c)), "()")
