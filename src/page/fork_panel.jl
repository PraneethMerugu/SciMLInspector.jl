# Fork dialog.

"""
    fork_panel(session, state, ctrl) -> (dom, open!)

Fork dialog inside the live section. `open!()` shows it for the steered run's current state, or for its
checkpoint where the user picks that, with the parameters of that point; every edit is planned at once, so
the panel shows what will happen and how faithfully the result can be exported, before anything runs.
"""
function fork_panel(session, st::SessionState, ctrl::LiveController)
    params = filter(d -> d.kind === :parameter && d.tunable, inspectable_symbols(st.adapter))
    is_open = Observable(false)
    title, state, history, init, preview, err, clock = (Observable("") for _ in 1:7)
    badge = Observable(Faithfulness(Exact))
    point = Ref{Union{Nothing, ForkPoint}}(nothing)
    base = Dict{Symbol, Float64}()
    inputs = [d => numberinput(0.0, "fork-param-$(d.name)"; name = "$(d.label) in the fork") for d in params]
    filling = Ref(false)
    function edits()
        out = Pair{Symbol, Float64}[]
        for (d, ni) in inputs
            v = ni.value[]
            (v isa Real && isfinite(v)) || throw(ArgumentError("$(d.label): enter a finite number"))
            Float64(v) == base[d.name] || push!(out, d.name => Float64(v))
        end
        return out
    end
    function replan!()
        pt = point[]
        pt === nothing && return nothing
        try
            it = find_item(st, pt.parent)
            rule = fork_rule(it)
            plan = plan_fork(rule, it.adapter, pt; edits = edits())
            changes = event_label.(plan.edits)
            preview[] = join([isempty(changes) ? "No changes: the fork repeats $(pt.parent)" : join(changes, " · "); rule isa DDEForkRule ? plan.notes[2:end] : preview_fork(rule, it.adapter, plan)], " · ")
            history[] = rule isa DDEForkRule ? "History: " * plan.notes[1] : ""
            init[] = rule isa DAEForkRule ? "Algebraic states: " * plan.notes[1] : ""
            badge[] = plan.faithfulness
            err[] = ""
        catch e
            e isa InterruptException && rethrow()
            preview[] = ""
            err[] = short_error(e)
        end
        return nothing
    end
    points = ForkPoint[]            # what the dialog can start from
    from = dropdown(["now"], "fork-from"; name = "Start the fork from")
    function open!()
        now_, saved = can_fork(ctrl), steered_item(ctrl).checkpoint
        pause!(ctrl)
        empty!(points)
        names = String[]
        offer!(name, pt) = (push!(points, pt); push!(names, "$name, $(time_label(st.adapter)) = $(_fmt(pt.t))"))
        now_.ok && offer!(is_following(st) ? "now" : "newest state", lock(() -> _current_point(ctrl), ctrl.lock))
        clock[] = is_following(st) ? "" : "The clock is at $(time_label(st.adapter)) = $(_fmt(something(cursor_time(st.cursor[]), NaN))). A fork can start from the newest state or from the checkpoint, not from there."
        can_fork(ctrl; point = saved).ok && offer!(_is_start(saved) ? "start" : "checkpoint", saved)
        isempty(points) && throw(ArgumentError(now_.reason))
        filling[] = true
        try
            from.option_index.val = 1
            from.options[] = names
            from.option_index[] = 1
        finally
            filling[] = false
        end
        show!(points[1])
        is_open[] = true
        return nothing
    end
    function show!(pt::ForkPoint)
        a = find_item(st, pt.parent).adapter
        point[] = pt
        filling[] = true
        try
            for (d, ni) in inputs
                base[d.name] = ni.value[] = Float64(param_value(a.integ, pt.p, d.key))
            end
        finally
            filling[] = false
        end
        states = state_descriptors(a)
        vals = ["$(d.label) = $(_fmt(value_from_snapshot(a.integ, d, pt.u, pt.p, pt.t)))" for d in states[1:min(end, 6)]]
        length(states) > 6 && push!(vals, "…")
        title[] = "Fork from $(pt.parent) at $(time_label(a)) = $(_fmt(pt.t))"
        state[] = join(vals, " · ")
        history[] = init[] = ""
        replan!()
        return nothing
    end
    track!(st, on(i -> (filling[] || !checkbounds(Bool, points, i) || show!(points[i]); nothing), from.option_index))
    for (_, ni) in inputs
        track!(st, on(_ -> (filling[] || replan!(); nothing), ni.value))
    end
    confirm = btn("Fork", "fork-confirm")
    cancel = btn("Cancel", "fork-cancel")
    track!(
        st, on(confirm.value) do _
            is_open[] || return nothing
            try
                fork!(ctrl; edits = edits(), point = point[])
                is_open[] = false
            catch e
                e isa InterruptException && rethrow()
                err[] = short_error(e)
            end
            nothing
        end
    )
    track!(st, on(_ -> (is_open[] = false; nothing), cancel.value))
    dom = DOM.div(
        message(title; role = "fork-title"),
        row(label("Start from"), grow(from); nowrap = true),
        message(clock; role = "fork-clock"),
        message(state; role = "fork-state"),
        DOM.div((row(label(d.label; title = symbol_tooltip(d)), grow(ni); nowrap = true) for (d, ni) in inputs)...; class = "si-fork-params"),
        message(history; role = "fork-history"),
        message(init; role = "fork-init"),
        message(preview; kind = "ok", role = "fork-preview"),
        message(err; kind = "error", role = "fork-error"),
        row(label("Export"), badge_dom(session, badge, "fork-badge"), DOM.div(; class = "si-grow"), cancel, confirm);
        class = "si-fork", dataSiRole = "fork-panel", dataOpen = map(o -> o ? "1" : "0", session, is_open),
        role = "group", ariaLabel = "Fork", onkeydown = js"event => { if (event.key === 'Escape') { $(is_open).notify(false); } }",
    )
    # the keyboard moves into the panel when it opens and back to the button when it closes
    Bonito.onjs(
        session, is_open, js"""open => {
            const panel = $(dom), button = panel.closest('.si-root').querySelector('[data-si-role="fork-open"]');
            if (open) { setTimeout(() => { const i = panel.querySelector('input'); if (i) { i.focus(); i.select(); } }, 50); }
            else if (panel.contains(document.activeElement) && button) { button.focus(); }
        }"""
    )
    return dom, open!
end

_badge_attrs(f::Faithfulness) = (; dataLevel = string(f.level), title = isempty(f.caveats) ? faith_label(f) : join(f.caveats, "; "))
badge_dom(session, f::Observable{Faithfulness}, role::AbstractString) = DOM.span(
    map(faith_label, session, f); class = "si-badge", dataSiRole = role,
    dataLevel = map(x -> _badge_attrs(x).dataLevel, session, f), title = map(x -> _badge_attrs(x).title, session, f),
)
