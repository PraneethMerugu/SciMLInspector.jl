# Trials: a saved run solved again while its parameters or initial values are moved. The trial takes the place
# of its base (the run it came from) in the session; the base stays behind it as a faint curve, the ghost.

"""
    Trial(base, resolver)

The edited copy of saved item `base`. `edits` are the wanted values by name, relative to the base. The run on
screen may lag behind them, and stays when a later solve fails. `notes` say what else the last result changed.
"""
struct Trial
    base::Symbol
    resolver::Resolver
    edits::Dict{Symbol, Float64}
    asked::Dict{Symbol, Float64}             # the edits a solve was last asked for
    notes::Observable{Vector{String}}
    changed::Observable{Int}                 # counts changes of `edits`
end

trial_id(base::Symbol) = Symbol(base, "_edited")

"""
    base_id(state, id = active item) -> Symbol

The run that a trial came from; any other item is its own base.
"""
base_id(st::SessionState, id::Symbol = st.active_item[]) = (b = findfirst(b -> trial_id(b) === id, _bases(st)); b === nothing ? id : _bases(st)[b])
_bases(st::SessionState) = collect(keys(st.trials))

"""
    is_trial(state, id) -> Bool

Whether an item is the edited copy of a saved run.
"""
is_trial(st::SessionState, id::Symbol) = base_id(st, id) !== id
has_trial(st::SessionState, base::Symbol) = any(it -> item_id(it) === trial_id(base), st.items)

"""
    is_ghost(state, id) -> Bool

Whether an item is drawn faint: the base of a trial, or the trial while its base is the active run.
"""
function is_ghost(st::SessionState, id::Symbol)
    b = base_id(st, id)
    has_trial(st, b) || return false
    return id === b ? st.active_item[] !== b : st.active_item[] === b
end

"""
    compared_items(state_or_plot) -> Vector{AbstractItem}

The `overlay_items` that are runs of their own, so not the ghost of the active run. With any, plots
use the color to tell runs apart.
"""
function compared_items(x::Clocked)
    st = session(x)
    b = base_id(st)
    return filter(it -> base_id(st, item_id(it)) !== b, overlay_items(x))
end

"""
    trial!(state, base) -> Trial

The trial of saved item `base`, made when it is first asked for. Nothing is solved yet.
"""
function trial!(st::SessionState, base::Symbol)
    return get!(st.trials, base) do
        it = find_item(st, base)
        a = run_adapter(it)
        a isa SolutionAdapter || throw(ArgumentError(resolve_availability(a).reason))
        src = provenance(it).source
        tr = Ref{Trial}()
        r = Resolver(a; parent = src isa ResolvedSource ? src.parent : base, on_result = o -> _show_outcome!(st, tr[], o), lock = st.ui_lock)
        # a passed check changes what is known about the export
        track!(
            st, on(r.availability) do av
                av.ok || (empty!(tr[].edits); empty!(tr[].asked); tr[].changed[] += 1)      # the sliders are off and show the run again
                st.items_version[] += 1
                nothing
            end
        )
        tr[] = Trial(base, r, Dict{Symbol, Float64}(), Dict{Symbol, Float64}(), Observable(String[]), Observable(0))
    end
end

"""
    set_trial_value!(state, base, desc, value; solve = true)

Want the parameter or initial value `desc` of saved run `base` to be `value`, and with `solve` start solving in the
background. When every value is that of the base again, its trial is dropped. Throws an `ArgumentError` for a
value that cannot be used.
"""
function set_trial_value!(st::SessionState, base::Symbol, d::SymbolDescriptor, value::Real; solve::Bool = true)
    tr = trial!(st, base)
    isfinite(value) || throw(ArgumentError("$(d.label): enter a finite number"))
    old = get(tr.edits, d.name, nothing)
    value == resolve_value(tr.resolver.adapter, d) ? delete!(tr.edits, d.name) : (tr.edits[d.name] = value)
    try
        solve && solve_trial!(st, tr)
    catch
        old === nothing ? delete!(tr.edits, d.name) : (tr.edits[d.name] = old)
        tr.changed[] += 1
        rethrow()
    end
    tr.changed[] += 1
    return tr
end

function solve_trial!(st::SessionState, tr::Trial)
    isempty(tr.edits) && return reset_trial!(st, tr.base)
    request!(tr.resolver, sort!(collect(tr.edits); by = first))
    merge!(empty!(tr.asked), tr.edits)
    return nothing
end

# Runs under `st.ui_lock`. A run that failed is not drawn: the last good one stays, and the page says so.
function _show_outcome!(st::SessionState, tr::Trial, o::ResolveOutcome)
    (o.status === :done && !isempty(tr.edits)) || return nothing
    id = trial_id(tr.base)
    it = resolved_item(id, o; label = _trial_label(st, tr.base))
    k = findfirst(x -> item_id(x) === id, st.items)
    if k === nothing
        push!(st.items, it)
        # a new edit starts with the original in view, also when it was hidden as another run
        ap = st.appearances[tr.base] = with_visibility(st.appearances[tr.base], true)
        st.appearances[id] = ItemAppearance(; ap.color, ap.plots)
    else
        st.items[k] = it
    end
    tr.notes[] == o.notes || (tr.notes[] = o.notes)
    # a result does not take the view away from another run that was made active meanwhile
    if base_id(st) === tr.base
        activate_item!(st, id)
        _move_selections!(st, tr.base, id)
    end
    st.data_version[] += 1
    return nothing
end

"""
    trial_changes(state, base) -> Vector{String}

What the edited run on screen has other than its base, such as `"a 2.2 → 1.7"`. The base may have been solved again itself,
so this is not what the exported code changes in the original problem.
"""
function trial_changes(st::SessionState, base::Symbol)
    a, b = run_adapter(find_item(st, base)), run_adapter(find_item(st, trial_id(base)))
    edited(x) = x.resolving.origin === nothing ? SymbolDescriptor[] : first.(x.resolving.origin.edits)
    out, t0 = String[], _fmt(Float64(_inner_problem(a.prob).tspan[1]))
    for d in unique(d -> d.name, [edited(a); edited(b)])
        old, new = resolve_value(a, d), resolve_value(b, d)
        old == new || push!(out, "$(d.label)$(d.kind === :state ? "($t0)" : "") $(_fmt(old)) → $(_fmt(new))")
    end
    return out
end

_trial_label(st::SessionState, base::Symbol) = item_label(find_item(st, base)) * " edited"
function _label_trial!(st::SessionState, base::Symbol)
    k = findfirst(it -> item_id(it) === trial_id(base), st.items)
    it = st.items[k]
    st.items[k] = SolutionItem(it.id, _trial_label(st, base), it.adapter, it.provenance)
    return nothing
end

# A picked state belongs to its run, but a trial stands for its base.
function _move_selections!(st::SessionState, from::Symbol, to::Symbol)
    for o in [st; st.plots]
        s = o.selection[]
        s isa StatePoint && s.item === from && (o.selection.val = StatePoint(to, s.t))
    end
    return nothing
end

"""
    reset_trial!(state, base)

Back to run `base` as it was: stop solving and drop its trial.
"""
function reset_trial!(st::SessionState, base::Symbol)
    tr = get(st.trials, base, nothing)
    tr === nothing && return nothing
    empty!(tr.edits)
    empty!(tr.asked)
    tr.changed[] += 1
    cancel!(tr.resolver)
    isempty(tr.notes[]) || (tr.notes[] = String[])
    has_trial(st, base) || return nothing
    id = trial_id(base)
    _move_selections!(st, id, base)
    st.active_item[] === id && activate_item!(st, base)
    filter!(it -> item_id(it) !== id, st.items)
    delete!(st.appearances, id)
    st.items_version[] += 1
    st.data_version[] += 1
    return nothing
end

"""
    keep_trial!(state, base) -> SolutionItem

Make the trial of `base` a run of its own, with the next free letter and color, and active. The base is an
ordinary run again.
"""
function keep_trial!(st::SessionState, base::Symbol)
    has_trial(st, base) || throw(ArgumentError("there is no edited run to keep"))
    tr, old = st.trials[base], trial_id(base)
    cancel!(tr.resolver)
    was, ap, id, active = find_item(st, old), st.appearances[old], _next_item_id(st), st.active_item[] === old
    # listeners look the active item up, so it must exist whenever they run
    filter!(it -> it !== was, st.items)
    delete!(st.appearances, old)
    it = _place_item!(st, SolutionItem(id, string(id), was.adapter, was.provenance))
    st.appearances[id] = ItemAppearance(; st.appearances[id].color, ap.visible, ap.plots)
    _move_selections!(st, old, id)
    active ? activate_item!(st, id) : (st.items_version[] += 1)
    empty!(tr.edits)
    empty!(tr.asked)
    tr.changed[] += 1
    isempty(tr.notes[]) || (tr.notes[] = String[])
    st.data_version[] += 1
    return it
end

close_trials!(st::SessionState) = foreach(tr -> close(tr.resolver), values(st.trials))
