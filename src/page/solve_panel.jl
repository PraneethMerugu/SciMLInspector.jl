# Parameters of a saved run: sliders that solve the whole run again (`trial.jl`).

const MAX_EDITED_STATES = 40

"""
    saved_parameters_section(session, state) -> DOM node | nothing

Parameters and initial values of the active saved run. A run that can be solved again has a slider for each;
any other shows the values and why there are none.
"""
function saved_parameters_section(session, st::SessionState)
    isempty(_listed_parameters(st.adapter)) && !_has_sliders(st) && return nothing
    shown = Observable((base_id(st), _has_sliders(st)))
    # sliders that turn out to be of no use are switched off where they are, not taken away
    follow = _ -> (b = base_id(st); now = (b, _has_sliders(st) || shown[] == (b, true)); shown[] == now || (shown[] = now); nothing)
    foreach(o -> track!(st, on(follow, o)), (st.active_item, st.items_version))
    listeners = Any[]
    body = map(session, shown) do (base, sliders)
        foreach(off, listeners)
        filter!(o -> !(o in listeners), st.observers)
        empty!(listeners)
        sliders ? _solve_controls(session, st, base, listeners) : _fixed_values(session, st, listeners)
    end
    return section("Parameters", body)
end

# stable sort: top-level parameters first, then one block per subsystem namespace
_listed_parameters(a::AbstractRunAdapter) = _by_group(filter(d -> d.kind === :parameter, inspectable_symbols(a)))
_by_group(params) = sort(params; by = d -> parameter_group(d.name))

function _has_sliders(st::SessionState)
    a = run_adapter(find_item(st, base_id(st)))
    return (needs_baseline(a) || resolve_availability(a).ok) && !isempty(resolve_symbols(a))
end

function _fixed_values(session, st::SessionState, listeners)
    why = resolve_availability(st.adapter)
    text = Observable("")
    fill! = _ -> (text[] = _saved_parameters(st, _listed_parameters(st.adapter)); nothing)
    fill!(nothing)
    _listen!(fill!, st, listeners, st.active_item, st.items_version)
    return DOM.div(
        DOM.pre(text; class = "si-pre", dataSiRole = "params"),
        st.adapter isa SolutionAdapter && !why.ok ? message("No sliders: $(why.reason)"; role = "solve-unavailable") : "";
        class = "si-stack",
    )
end

function _listen!(f, st::SessionState, listeners, observables...)
    for o in observables
        push!(listeners, on(f, o))
        track!(st, listeners[end])
    end
    return nothing
end

function _solve_controls(session, st::SessionState, base::Symbol, listeners)
    tr = trial!(st, base)
    r = tr.resolver
    a = r.adapter
    symbols = resolve_symbols(a)
    params, states = _by_group(filter(d -> d.kind === :parameter, symbols)), filter(d -> d.kind === :state, symbols)
    fixed = filter(d -> !any(p -> p.name === d.name, params), _listed_parameters(a))
    status, detail = _solve_status(session, st, tr, listeners)
    nodes, group = Any[], ""
    for d in params
        g = parameter_group(d.name)
        g == group || push!(nodes, DOM.div(g; class = "si-label si-group", dataSiGroup = g))
        group = g
        push!(nodes, _value_editor(st, tr, d, listeners))
    end
    if !isempty(fixed)
        txt = _grouped_lines(d -> "$(d.label) = $(_fmt(Float64(evaluate_symbol(a, d, 1))))", fixed)
        push!(nodes, DOM.div("Fixed (not tunable)"; class = "si-label si-group"), DOM.pre(txt; class = "si-pre", dataSiRole = "params-fixed"))
    end
    initial = ()
    if !isempty(states)
        rest = length(states) - MAX_EDITED_STATES
        initial = (
            DOM.details(
                DOM.summary("Initial values"; class = "si-label"),
                DOM.div(
                    [_value_editor(st, tr, d, listeners) for d in states[1:min(end, MAX_EDITED_STATES)]]...,
                    rest > 0 ? DOM.div("$rest more cannot be edited here"; class = "si-label") : ""; class = "si-fold-body",
                );
                class = "si-initial", dataSiRole = "initial-values", (isempty(params) ? (; open = true) : (;))...,
            ),
        )
    end
    unusable = Observable(_is_unusable(r))
    _listen!(av -> (unusable[] = _is_unusable(r); nothing), st, listeners, r.availability)
    group_of(children...) = DOM.fieldset(children...; class = "si-stack si-sliders", disabled = unusable)
    return DOM.div(status, group_of(nodes...), detail, group_of(initial...); class = "si-stack")
end
_is_unusable(r::Resolver) = !r.availability[].ok && !needs_baseline(r.adapter)

# How the last solve went and what to do with its result, in one line, and a longer text for below the sliders. The
# line keeps its height, so nothing moves under the pointer while a slider is dragged.
function _solve_status(session, st::SessionState, tr::Trial, listeners)
    r = tr.resolver
    line, tip, detail, level, keep = Observable(""), Observable(""), Observable(""), Observable("muted"), Observable("")
    state, edited, check = Observable("idle"), Observable("0"), Observable("0")
    update = function (_)
        s, new = r.status[], has_trial(st, tr.base)
        for (o, x) in (
                state => string(s), edited => new ? "1" : "0", check => needs_baseline(r.adapter) && s === :idle ? "1" : "0",
                line => _solve_line(tr, s), tip => _solve_tip(tr), detail => last(_solve_detail(st, tr, s)), level => first(_solve_detail(st, tr, s)), keep => "Keep as $(_next_item_id(st))",
            )
            o[] == x || (o[] = x)
        end
        return nothing
    end
    update(nothing)
    _listen!(update, st, listeners, r.status, r.message, r.availability, tr.notes, tr.changed, st.items_version)
    press = Observable("")
    _listen!(st, listeners, press) do action
        run_ui_task!(st; on_error = e -> (detail[] = short_error(e))) do
            action == "check" ? check!(r) : action == "cancel" ? cancel!(r) : action == "reset" ? reset_trial!(st, tr.base) : has_trial(st, tr.base) && keep_trial!(st, tr.base)
        end
        nothing
    end
    button(text, action, title) = DOM.button(text; class = "si-chip", dataSiRole = "solve-$action", dataSiSolve = action, title)
    status = DOM.div(
        DOM.span(line; class = "si-label si-grow", dataSiRole = "solve-status", ariaLive = "polite", title = tip, tabindex = "-1"),
        button("Check now", "check", "Solve the unchanged run once, to see whether the assumed solver options reproduce it"),
        button("Cancel", "cancel", "Stop this solve"),
        button("Reset", "reset", "Drop the edited run and go back to the original"),
        button(keep, "keep", "Keep the edited run as a new one, to compare it with others");
        class = "si-row nowrap si-solve", dataSiRole = "solve", dataState = state, dataEdited = edited, dataCheck = check,
        onclick = js"""event => {
            const b = event.target.closest('[data-si-solve]');
            if (b) { $(press).notify(b.dataset.siSolve); }
        }""",
    )
    return status, DOM.div(detail; class = "si-msg si-solve-detail", dataSiRole = "solve-detail", dataLevel = level, ariaLive = "polite")
end

function _solve_line(tr::Trial, s::Symbol)
    r = tr.resolver
    s === :checking && return "Checking…"
    s === :solving && return "Solving…"
    s !== :unavailable && tr.asked != tr.edits && return "Let go to solve"       # a slow run, still being dragged
    s === :unavailable && return "Sliders are off"
    s === :done && !isempty(tr.edits) && isfinite(r.duration[]) && return "Solved in $(_seconds(r.duration[]))"
    s in (:failed, :rejected, :timeout) && return "Not solved"
    s === :cancelled && return "Stopped"
    return "Drag to solve again"
end
_seconds(s::Real) = s < 1 ? "$(max(1, round(Int, 1000s))) ms" : "$(_fmt(s)) s"

# `(level, text)` with the level `"error"`, `"warn"` or `"muted"`.
function _solve_detail(st::SessionState, tr::Trial, s::Symbol)
    r = tr.resolver
    a = r.adapter
    if s in (:failed, :rejected, :timeout, :cancelled)
        # the sliders keep the wanted values, so say what is drawn
        now = has_trial(st, tr.base) ? join(["the edited run"; trial_changes(st, tr.base)], " · ") : "the original"
        s === :cancelled && return "muted", isempty(tr.edits) ? "" : "The plots still show $now."
        return "error", "$(_sentence(r.message[])) The plots still show $now."
    end
    needs_baseline(a) && return "muted", _options_given(a) ? "The first change also solves the unchanged run, to check the given options." :
        "A solution does not store its solver options. The first change checks the assumed ones on the unchanged run."
    s === :unavailable && return "warn", _sentence(r.availability[].reason)
    doubt = _options_doubt(a)
    doubt === nothing || return "warn", "With the given options, $(_sentence(doubt; upper = false)) The edited run uses them anyway."
    notes = s === :done && !isempty(tr.edits) ? filter(n -> !(n == ASSUMED_OPTIONS || startswith(n, "with the given options")), tr.notes[]) : String[]
    _options_given(a) || push!(notes, "solver options are assumed: callbacks or limits that had no effect in the original run are unknown. Pass `solve_kwargs` to be sure")
    return "muted", isempty(notes) ? "" : join(uppercasefirst.(notes), ". ") * "."
end

_sentence(s::AbstractString; upper::Bool = true) = (upper ? uppercasefirst(s) : String(s)) * (endswith(s, r"[.!?]") ? "" : ".")

# Where the solver options come from.
function _solve_tip(tr::Trial)
    a = tr.resolver.adapter
    _options_given(a) && return "With the solver options given to `inspect`"
    b = _root(a).resolving.baseline
    return "With assumed solver options" * (b === nothing ? "" : ": $(b.message)")
end

# Number, reset button and slider of one value. While it is dragged the run is solved only if that is quick,
# otherwise when it is let go.
function _value_editor(st::SessionState, tr::Trial, d::SymbolDescriptor, listeners)
    a = tr.resolver.adapter
    v0 = Float64(resolve_value(a, d))
    wanted() = get(tr.edits, d.name, v0)
    initial = d.kind === :state
    name = initial ? "$(d.label) at the start" : d.label
    vals = resolve_range(a, d)
    nearest(vs, v) = argmin(abs.(vs .- v))
    let_go, problem, others, said = Observable(0), Observable(""), Observable(""), Observable(_fmt(wanted()))
    # `change` comes once, after the last `input` of a drag
    sl = slider(
        vals, "param-$(d.name)"; name = "$name slider", value = vals[nearest(vals, wanted())], ariaValuetext = said,
        onchange = js"event => { $(let_go).notify(event.target.valueAsNumber); }",
    )
    ni = numberinput(wanted(), "param-input-$(d.name)"; name)
    rst = btn("↺", "param-reset-$(d.name)"; compact = true, title = "Reset $name to $(_fmt(v0))")
    syncing, applying, latest = Ref(false), Ref(false), Ref(wanted())
    _listen!(v -> (said[] = _fmt(v); nothing), st, listeners, ni.value)      # the browser itself would read out the position
    # show a value in both widgets without asking for it again
    show! = v -> begin
        syncing[] = true
        try
            vs = vals[1] <= v <= vals[end] ? vals : _fit_range(vals, v)
            sl.values[] == vs || (sl.values[] = vs)
            i = nearest(vs, v)
            sl.index[] == i || (sl.index[] = i)
            isequal(ni.value[], v) || (ni.value[] = v)
        finally
            syncing[] = false
        end
        nothing
    end
    # Tasks may run late and out of order, so each takes the newest value. The widgets show it already: setting them
    # from here would pull the slider back under the pointer.
    want! = (v; solve = true) -> begin
        base_id(st) === tr.base || return nothing      # a last event of sliders that are being replaced
        latest[] = v
        run_ui_task!(st; on_error = e -> (problem[] = short_error(e); applying[] = false; show!(wanted()))) do
            applying[] = true
            set_trial_value!(st, tr.base, d, latest[]; solve)
            applying[] = false
            isempty(problem[]) || (problem[] = "")
        end
        nothing
    end
    _listen!(st, listeners, sl.index) do i
        (syncing[] || !checkbounds(Bool, sl.values[], i)) && return nothing
        v = sl.values[][i]
        syncing[] = true
        try
            ni.value[] = v
        finally
            syncing[] = false
        end
        want!(v; solve = follows_drag(tr.resolver))
    end
    _listen!(i -> (checkbounds(Bool, sl.values[], i) && want!(sl.values[][i]); nothing), st, listeners, let_go)
    _listen!(st, listeners, ni.value) do v
        syncing[] && return nothing
        isfinite(v) && show!(v)
        want!(v)
    end
    _listen!(_ -> (show!(v0); want!(v0)), st, listeners, rst.value)
    _listen!(_ -> (v = wanted(); applying[] || isequal(ni.value[], v) || show!(v); nothing), st, listeners, tr.changed)
    if !initial
        compare! = _ -> (t = _other_values(st, tr.base, d, v0); others[] == t || (others[] = t); nothing)
        compare!(nothing)
        _listen!(compare!, st, listeners, st.items_version)
    end
    return DOM.div(
        row(label(initial ? "$(d.label)(0)" : d.label; title = symbol_tooltip(d)), DOM.div(ni; class = "si-grow"), rst; nowrap = true),
        sl, message(problem; kind = "error", role = "param-error-$(d.name)"), message(others; role = "param-others-$(d.name)");
        class = "si-param", dataSiParam = String(d.name), dataSiBound = "",
    )
end

# Where the other saved runs have another value: `"B: 2.0, C: 3.5"`.
function _other_values(st::SessionState, base::Symbol, d::SymbolDescriptor, v0::Real)
    out = String[]
    for it in st.items
        it isa SolutionItem && base_id(st, item_id(it)) !== base || continue
        v = try
            Float64(evaluate_symbol(run_adapter(it), d, 1))
        catch e
            e isa InterruptException && rethrow()
            continue
        end
        v == v0 || push!(out, "$(item_label(it)): $(_fmt(v))")
    end
    return join(out, ", ")
end
