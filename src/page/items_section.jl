# List of runs, and of the members of an ensemble.

# Item rows are rebuilt as plain DOM whenever the list changes. Clicks are handled once, on the
# container, so no listener has to follow the rows.
function items_section(session, st::SessionState, ctrl::Union{Nothing, LiveController})
    action, problem = Observable(""), Observable("")
    a = st.adapter
    # conditions whose members are listed; a pure replicate ensemble starts open
    expanded = Observable(a isa EnsembleAdapter && length(a.conditions) == 1 ? Set([1]) : Set{Int}())
    query, typed = Observable(""), Observable("")
    track!(
        st, on(action) do s
            # hiding or removing a run may bring back a color bar, which is a new block
            run_ui_task!(st; on_error = e -> (problem[] = short_error(e))) do
                item_action!(st, ctrl, expanded, s)
                isempty(problem[]) || (problem[] = "")
            end
            nothing
        end
    )
    ens = a isa EnsembleAdapter
    swatches = map((_...) -> ens ? condition_swatches(st) : Makie.RGBAf[], session, st.view_version, st.plots_version, st.theme, st.expr_version, ens ? st.cursor : Observable(0); ignore_equal_values = true)
    rows = map(session, st.items_version, st.theme, st.plots_version, expanded, query, ens ? st.selection : Observable(NoSelection()), swatches) do _, th, _, open_, q, _, _
        DOM.div(_item_rows(st, th, open_, q)...; class = "si-items")
    end
    onclick = js"""event => {
        const b = event.target.closest('[data-si-item-action]');
        if (!b) { return; }
        const act = b.dataset.siItemAction, id = act.slice(act.indexOf(':') + 1);
        if (act.startsWith('rename:')) {
            // the name turns into a field until Enter, or Escape for no change
            const name = b.closest('.si-item').querySelector('[data-si-item-name]'), field = document.createElement('input');
            field.value = name.dataset.siItemName; field.className = 'si-name'; field.maxLength = 40;
            field.dataset.siRole = 'item-name-' + id; field.setAttribute('aria-label', 'Name of run ' + id);
            let open = true;
            const close = (ok, stay) => { if (!open) { return; } open = false; const v = field.value; field.replaceWith(name); if (stay) { b.focus(); } if (ok && v.trim() !== name.dataset.siItemName) { $(action).notify('rename:' + id + ':' + v); } };
            field.addEventListener('keydown', e => { e.stopPropagation(); if (e.key === 'Enter') { e.preventDefault(); close(true, true); } else if (e.key === 'Escape') { close(false, true); } });
            field.addEventListener('blur', () => close(true, false));
            name.replaceWith(field); field.focus(); field.select();
        } else if (act.startsWith('remove:') && b.dataset.sure !== '1') {
            // a removed run is gone: ask on the button itself
            b.dataset.sure = '1'; const was = b.innerText, name = b.getAttribute('aria-label'); b.innerText = 'Remove?'; b.setAttribute('aria-label', name + '? Press again');
            setTimeout(() => { b.dataset.sure = '0'; b.innerText = was; b.setAttribute('aria-label', name); }, 3000);
        } else { $(action).notify(act); }
    }"""
    search = ()
    if a isa EnsembleAdapter && member_count(a) > 12
        tf = textfield(
            "", "items-filter"; name = "Filter conditions or members", placeholder = "filter conditions or #member",
            oninput = js"event => $(typed).notify(event.target.value)",
        )
        track!(st, on(v -> (query[] = strip(v); nothing), typed))
        track!(st, on(v -> (query[] = strip(v); nothing), tf.value))
        search = (tf,)
    end
    return section("Items", search..., DOM.div(rows; onclick, dataSiRole = "items"), message(problem; kind = "error", role = "items-error"); role = "items")
end

"""
    item_action!(state, controller, expanded, action)

Do what an item row asks for: `"steer:B"`, `"eye:B"`, `"plot:B:2"`, `"rename:B:low a"`, `"remove:B"`, and for ensembles `"expand:3"`,
`"mode:3"`, `"hide:3"`, `"condition:3"`, `"member:9"`, `"pin:9"`, `"unpin:pin-9"`.
"""
function item_action!(st::SessionState, ctrl::Union{Nothing, LiveController}, expanded::Observable{Set{Int}}, action::AbstractString)
    verb, id = split(action, ':'; limit = 2)
    locked(f) = ctrl === nothing ? f() : lock(f, ctrl.lock)
    if verb == "steer"
        ctrl === nothing ? activate_run!(st, Symbol(id)) : steer!(ctrl, Symbol(id))
    elseif verb == "eye"
        nm = Symbol(id)
        # with an edited run in front, this is about the original; elsewhere about both
        has_trial(st, nm) && base_id(st) !== nm && (st.appearances[trial_id(nm)] = with_visibility(st.appearances[trial_id(nm)], !st.appearances[nm].visible))
        nm === st.active_item[] || locked(() -> set_item_visible!(st, nm, !st.appearances[nm].visible))
    elseif verb == "plot"
        nm, k = split(id, ':')
        slots, k = something(st.appearances[Symbol(nm)].plots, collect(eachindex(st.plots))), parse(Int, k)
        new = k in slots ? filter(!=(k), slots) : sort!([slots; k])
        locked(() -> set_item_plots!(st, Symbol(nm), length(new) == length(st.plots) ? nothing : new))
    elseif verb == "rename"
        nm, text = split(id, ':'; limit = 2)
        locked(() -> rename_item!(st, Symbol(nm), text))
    elseif verb == "remove"
        locked(() -> remove_item!(st, Symbol(id)))
    elseif verb == "unpin"
        unpin!(st, Symbol(id))
        _pins_changed!(st)
    else
        k = parse(Int, id)
        if verb == "expand"
            expanded[] = symdiff(expanded[], Set([k]))
        elseif verb == "mode"
            set_condition_mode!(st, k, CONDITION_MODES[mod1(findfirst(==(condition_mode(st, k)), CONDITION_MODES) + 1, 3)])
        elseif verb == "hide"
            shown = condition_mode(st, k) !== :hidden
            shown || delete!(st.condition_modes, k)
            set_condition_mode!(st, k, shown ? :hidden : condition_mode(st, k))
        elseif verb == "condition"
            select!(st, ConditionSelection(st.active_item[], k))
        elseif verb == "member"
            select!(st, MemberSelection(st.active_item[], k))
        elseif verb == "pin"
            pin!(st, k)
            _pins_changed!(st)
        end
    end
    return nothing
end

# A comparison offers the pinned members in its settings.
_pins_changed!(st::SessionState) = (any(ps -> ps.canvas isa CompareCanvas, st.plots) && (st.plots_version[] += 1); nothing)

function _item_rows(st::SessionState, th::InspectorTheme, open_::Set{Int}, query::AbstractString)
    pins = AbstractItem[it for it in st.items if it isa PinnedItem]
    rows = Any[]
    for it in st.items
        (it isa PinnedItem || is_trial(st, item_id(it))) && continue      # an edited run shares the row of its base
        push!(rows, _item_row(st, it, th))
        it isa EnsembleItemGroup && append!(rows, _condition_rows(st, it, th, open_, query))
    end
    isempty(pins) || push!(rows, DOM.div("Pinned"; class = "si-label si-group"))
    append!(rows, [_item_row(st, it, th) for it in pins])
    return rows
end

const MAX_GROUP_ROWS = 80

function _condition_rows(st::SessionState, g::EnsembleItemGroup, th::InspectorTheme, open_::Set{Int}, query::AbstractString)
    a, sel = g.adapter, st.selection[]
    q = lowercase(query)
    hit(text) = isempty(q) || occursin(q, lowercase(text))
    tag(i) = "#$i"
    shown = filter(cg -> hit(cg.label) || any(i -> tag(i) == q, cg.members), a.conditions)
    member, cond = sel isa MemberSelection ? sel.member : nothing, sel isa ConditionSelection ? sel.condition : 0
    rows, swatches = Any[], condition_swatches(st)
    swatch(k) = (c = swatches[k]; DOM.span(""; class = "si-swatch", style = "background:rgb($(join((round(Int, 255 * x) for x in (c.r, c.g, c.b)), ",")))"))
    pin(i) = (pinned = any(it -> item_id(it) === Symbol("pin-", i), st.items); DOM.button(pinned ? "Unpin" : "Pin"; class = "si-chip", dataSiRole = "member-pin-$i", dataSiItemAction = pinned ? "unpin:pin-$i" : "pin:$i", title = "Keep #$i in every plot, whatever is selected"))
    for cg in shown[1:min(end, MAX_GROUP_ROWS)]
        k = cg.id
        if length(cg.members) == 1          # nothing to open or to average: the row is the member
            i, vis = only(cg.members), condition_mode(st, k) !== :hidden
            eye = a.summary ? () : (DOM.button(icon(vis ? "eye" : "eye-off"); class = "si-chip", dataSiRole = "condition-eye-$k", dataSiItemAction = "hide:$k", title = vis ? "Hide in time plots" : "Show in time plots", ariaLabel = "$(vis ? "Hide" : "Show") $(cg.label)"),)
            push!(
                rows, DOM.div(
                    row(
                        swatch(k),
                        DOM.button(cg.label * (a.ok[i] ? "" : " · $(_outcome(a, i))"); class = "si-link si-grow", dataSiRole = "condition-$k", dataSiItemAction = "member:$i", title = "Select member #$i"),
                        DOM.span("#$i"; class = "si-label"), pin(i), eye...; nowrap = true,
                    );
                    class = "si-condition", dataActive = k == cond || i == member ? "1" : "0", dataVisible = vis ? "1" : "0",
                )
            )
            continue
        end
        isopen_ = k in open_ || any(i -> tag(i) == q, cg.members)
        mode = condition_mode(st, k)
        drawn = a.summary ? () : (DOM.button("draw: $mode"; class = "si-chip", dataSiRole = "condition-mode-$k", dataSiItemAction = "mode:$k", ariaLabel = "$(cg.label) in time plots: $mode. Press for the next", title = "Drawn in time plots as: members, mean or hidden. Click for the next."),)
        push!(
            rows, DOM.div(
                row(
                    DOM.button(isopen_ ? "▾" : "▸"; class = "si-chip", dataSiRole = "condition-expand-$k", dataSiItemAction = "expand:$k", ariaLabel = isopen_ ? "Hide members" : "Show members"),
                    swatch(k),
                    DOM.button(cg.label; class = "si-link si-grow", dataSiRole = "condition-$k", dataSiItemAction = "condition:$k", title = "Select this condition"),
                    DOM.span("($(length(cg.members)))"; class = "si-label"), drawn...; nowrap = true,
                );
                # a closed condition stands for the selected member in it
                class = "si-condition", dataActive = k == cond || (!isopen_ && member in cg.members) ? "1" : "0",
            )
        )
        isopen_ || continue
        for i in cg.members[1:min(end, MAX_GROUP_ROWS)]
            push!(
                rows, DOM.div(
                    row(
                        DOM.button("#$i" * (a.ok[i] ? "" : " · $(_outcome(a, i))"); class = "si-link si-grow", dataSiRole = "member-$i", dataSiItemAction = "member:$i", title = "Select this member"),
                        pin(i); nowrap = true,
                    );
                    class = "si-member", dataActive = i == member ? "1" : "0",
                )
            )
        end
        length(cg.members) > MAX_GROUP_ROWS && push!(rows, DOM.div("$(length(cg.members) - MAX_GROUP_ROWS) more members: use the filter"; class = "si-label si-wrap"))
    end
    length(shown) > MAX_GROUP_ROWS && push!(rows, DOM.div("$(length(shown) - MAX_GROUP_ROWS) more conditions: use the filter"; class = "si-label si-wrap"))
    isempty(shown) && push!(rows, DOM.div("nothing matches the filter"; class = "si-label"))
    return rows
end

function _item_row(st::SessionState, it::AbstractItem, th::InspectorTheme)
    id = item_id(it)
    edited = has_trial(st, id)
    shown = edited ? find_item(st, trial_id(id)) : it                       # the row of an edited run is about the edited one
    act, vis = item_id(shown) === st.active_item[] || id === st.active_item[], is_visible(st, id)
    f = item_faithfulness(shown)
    color = item_color(st.appearances[id], th)
    chip(txt, role, action, title; attrs...) = DOM.button(txt; style = button_style(; compact = true), dataSiRole = role, dataSiItemAction = action, title, attrs...)
    several = it isa SolutionItem && length(st.items) > 1
    named = (; dataSiItemName = item_label(it))
    name = if is_steerable(it)
        chip(item_label(it), "item-steer-$id", "steer:$id", act ? "Steering $id" : "Steer $id"; named...)
    elseif several
        chip(item_label(shown), "item-steer-$id", "steer:$(item_id(shown))", "$(item_label(shown)): " * (act ? "colors, parameters and exports refer to this run" : "make this the active run"); named...)
    elseif it isa PinnedItem
        i = it.item.provenance.source.member
        chip(item_label(it), "item-select-$id", "member:$i", "Select member #$i")
    else
        DOM.b(item_label(it); named...)
    end
    buttons = Any[]
    run = it isa Union{SolutionItem, LiveBranchItem}
    run && !(run_adapter(it) isa SummaryRunAdapter) && push!(buttons, chip(icon("pen"), "item-rename-$id", "rename:$id", "Rename"; ariaLabel = "Rename $(item_label(it))"))
    if length(st.items) > 1 && !(it isa AbstractItemGroup)
        push!(buttons, chip(icon(vis ? "eye" : "eye-off"), "item-eye-$id", "eye:$id", edited ? (vis ? "Hide the original" : "Show the original, faint") : act ? "The steered item is always drawn" : vis ? "Hide $(item_label(it))" : "Show $(item_label(it))"; ariaLabel = (vis ? "Hide " : "Show ") * (edited ? "the original of $(item_label(it))" : item_label(it))))
    end
    run && !act && push!(buttons, chip("✕", "item-remove-$id", "remove:$id", "Remove this run"; ariaLabel = "Remove $(item_label(it))"))
    it isa PinnedItem && push!(buttons, chip("✕", "item-remove-$id", "unpin:$id", "Unpin"; ariaLabel = "Unpin $(item_label(it))"))
    # in which plots an item other than the active one is drawn
    slots = ()
    if !act && vis && length(st.plots) > 1
        in_plots = st.appearances[id].plots
        slots = (
            row(
                label("in plots"),
                [
                    DOM.button(
                            string(k); class = "si-chip", dataSiRole = "item-plot-$id-$k", dataSiItemAction = "plot:$id:$k",
                            ariaPressed = string(in_plots === nothing || k in in_plots), title = "Draw $(item_label(it)) in plot $k", ariaLabel = "Draw $(item_label(it)) in plot $k",
                        ) for k in eachindex(st.plots)
                ]...; nowrap = true
            ),
        )
    end
    return DOM.div(
        row(
            DOM.span(""; class = "si-swatch", style = "background:$color"), name,
            DOM.span(!act ? "" : is_steerable(it) ? "steering" : several ? "active" : ""; class = "si-label"), DOM.div(; class = "si-grow"),
            buttons...; nowrap = true,
        ),
        row(
            DOM.div(edited ? join(["edited"; trial_changes(st, id)], " · ") : item_source_line(it); class = "si-item-source si-grow", dataSiRole = "item-source-$id"),
            DOM.span(faith_label(f); class = "si-badge", dataSiRole = "item-badge-$id", _badge_attrs(f)...); nowrap = true,
        ), slots...;
        class = "si-item", dataSiRole = "item-$id", dataActive = act ? "1" : "0", dataEdited = edited ? "1" : "0", dataVisible = vis ? "1" : "0",
    )
end
