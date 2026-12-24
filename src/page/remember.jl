# How a view keeps its arrangement: a reloaded page and a notebook cell that runs again open the way the
# user left them, as long as the code asks for the same workspace as before.

"""
    LastWorkspace(asked)

The arrangement last used in a view. `asked` is what the code asked for; `last` is `nothing`, the session
that changed most recently, or its saved arrangement. `runs` made the runs of the view: edited runs that were
kept come back in a new page only as long as it is the same.
"""
mutable struct LastWorkspace
    const asked::Any
    last::Any
    runs::Any
end
LastWorkspace(asked) = LastWorkspace(asked, nothing, nothing)

# Remember `st` whenever something in it is changed.
function watch_workspace!(lw::LastWorkspace, st::SessionState)
    for o in (st.plots_version, st.view_version, st.items_version, st.expr_version, st.selection, st.cursor, st.theme)
        track!(st, on(_ -> (lw.last = st; nothing), o; priority = -20))
    end
    return st
end

_saved(x) = x
function _saved(st::SessionState)
    return try
        (; workspace = workspace_spec(st), theme = st.theme[], kept = _kept_runs(st), st.items_made)
    catch e
        e isa InterruptException && rethrow()
        @debug "the arrangement of a closed view could not be saved" exception = e
        nothing
    end
end

# Edited runs that were kept, with caches of their own for another page.
_kept_runs(st::SessionState) = SolutionItem[
    SolutionItem(it.id, it.label, _fresh_adapter(it.adapter), it.provenance) for it in st.items if
        it isa SolutionItem && it.provenance.source isa ResolvedSource && !is_trial(st, it.id)
]
_fresh_adapter(a::SolutionAdapter) = SolutionAdapter(a.sol; a.prob, a.invariants, a.resolving)

# Do not keep the figure of a closed session alive.
save_workspace!(lw::LastWorkspace, st::SessionState) = (lw.last === st && (lw.last = _saved(st)); nothing)
save_workspace!(lw::LastWorkspace) = (lw.last = _saved(lw.last); nothing)

# What of an arrangement still makes sense for `adapters`: a live run starts over without its forks, and
# an ensemble may have fewer members.
function carry_over(w::WorkspaceSpec, adapters, kept = ())
    a = first(adapters)
    ids = Set{Symbol}(_run_id(k) for k in eachindex(adapters))
    union!(ids, item_id.(kept))
    a isa EnsembleAdapter && push!(ids, :ens)
    known(s::ItemSpec) = s.item isa Int ? a isa EnsembleAdapter && s.item <= member_count(a) : s.item in ids
    live = a isa IntegratorAdapter
    items = filter(known, w.items)
    # the only run of a new live view is steered, so it cannot be hidden
    live && (items = filter(s -> s != ItemSpec(s.item), [ItemSpec(s.item; s.label, s.color, s.plots) for s in items]))
    pins = Set(Symbol("pin-", s.item) for s in items if s.item isa Int)
    plots = AbstractPlotSpec[p isa CompareSpec && p.with !== :previous && !(p.with in pins) ? CompareSpec(; p.metric, p.reduce) : p for p in w.plots]
    sel(s) = s === nothing || (id = selection_item(s); (id === nothing || id in ids) && _still_there(s, a)) ? s : nothing
    own = live ? () : [k => haskey(v, :selection) && sel(v.selection) === nothing ? merge(v, (; selection = NoSelection())) : v for (k, v) in w.own]
    return WorkspaceSpec(
        plots; w.layout, w.links, own, items, conditions = [k => m for (k, m) in w.conditions if a isa EnsembleAdapter && k <= length(a.conditions)],
        active = w.active in ids ? w.active : nothing, w.expression, cursor = live ? nothing : w.cursor,
        selection = live && w.selection isa StatePoint ? nothing : sel(w.selection),
    )
end
_still_there(s::AbstractSelection, a::AbstractRunAdapter) = resolve(s, a, cursor_at(a, 1)).status !== :absent
# a tracked object may appear after the first frame; while it is absent the readout says so
_still_there(::Union{StatePoint, NoSelection, AbstractEntitySelection}, ::AbstractRunAdapter) = true

# --- notebook cells -------------------------------------------------------------------------

# Arrangements by (notebook, cell, number of the view in the cell). They are small and die with the process.
const _CELL_WORKSPACES = Dict{Tuple{String, String, Int}, LastWorkspace}()
const _CELL_VIEWS = Dict{Tuple{String, String}, Int}()     # open views of a cell
const _CELL_LOCK = ReentrantLock()

function _host_cell()
    ctx = slate_context()
    cell, nb = _ctx_get(ctx, :cell), string(_ctx_get(ctx, :docid, ""))
    isempty(nb) && (nb = string(_ctx_get(ctx, :notebook, "")))
    id = cell isa Function ? string(cell()) : cell === nothing ? "" : string(cell)
    return isempty(id) ? nothing : (nb, id)
end

# The memory of this view, which is that of the cell's previous run when the code asks for the same workspace,
# and the name of the view: (notebook, cell, number), or `nothing` outside a cell.
function cell_workspace(asked)
    key = _host_cell()
    key === nothing && return LastWorkspace(asked), nothing
    return lock(_CELL_LOCK) do
        n = _CELL_VIEWS[key] = get(_CELL_VIEWS, key, 0) + 1
        old = get(_CELL_WORKSPACES, (key..., n), nothing)
        lw = old !== nothing && isequal(old.asked, asked) ? old : LastWorkspace(asked)
        _CELL_WORKSPACES[(key..., n)] = lw
        # the host calls this before the cell runs again
        register_host_cleanup!() do
            save_workspace!(lw)
            lock(() -> (_CELL_VIEWS[key] = max(0, get(_CELL_VIEWS, key, 1) - 1)), _CELL_LOCK)
        end
        lw, (key..., n)
    end
end
