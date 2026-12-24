# Small sections: expression, model, diagnostics, selection, export.

function _example_expr(a::AbstractRunAdapter)
    is_field(a) && return "u > u_mean"
    s = filter(d -> d.kind in (:state, :observed), inspectable_symbols(a))
    length(s) >= 2 && return "$(s[1].name) * $(s[2].name)"
    length(s) == 1 && return "2 * $(s[1].name)"
    return "1 + 1"
end

function expression_section(session, st::SessionState)
    tf = textfield(st.expr_text[], "expr"; name = "Expression", placeholder = _example_expr(st.adapter))
    ev = btn("Eval", "expr-eval")
    clr = btn("Clear", "expr-clear"; compact = true)
    track!(st, on(_ -> (apply_expression!(st, tf.value[]); nothing), ev.value))
    # Enter (the field's change event) evaluates too; skip when the text is already applied
    track!(st, on(v -> (strip(v) == st.expr_text[] || apply_expression!(st, v); nothing), tf.value))
    track!(
        st, on(clr.value) do _
            tf.value[] = ""
            apply_expression!(st, "")
            nothing
        end
    )
    return fold_section(
        "Expression",
        row(grow(tf), ev, clr; nowrap = true),
        message(st.expr_status; kind = "ok", role = "expr-status"),
        message(st.expr_error; kind = "error", role = "expr-error");
        open = !isempty(st.expr_text[]), note = map(t -> isempty(t) ? "none" : t, session, st.expr_text),
    )
end

function model_section(session, st::SessionState)
    eqs = attempt(() -> model_equations(adapter_root(st.adapter)), String[], "the equations of the model")
    isempty(eqs) && return nothing
    return fold_section("Model", DOM.pre(join(eqs, "\n"); class = "si-pre", dataSiRole = "model-equations"); note = "$(length(eqs)) equation$(length(eqs) == 1 ? "" : "s")")
end

# Closed while all is well; a warning opens it.
function diagnostics_section(session, st::SessionState)
    problems(items) = count(d -> d.level in (:warn, :error), items)
    bad = map(d -> problems(d) > 0, session, st.diagnostics; ignore_equal_values = true)
    note = map(d -> (n = problems(d); n == 0 ? "no warnings" : n == 1 ? "1 warning" : "$n warnings"), session, st.diagnostics; ignore_equal_values = true)
    dom = fold_section("Diagnostics", diagnostics_dom(session, st.diagnostics); open = bad[], note)
    Bonito.onjs(session, bad, js"v => { if (v) { $(dom).open = true; } }")
    return dom
end

function selection_section(session, st::SessionState)
    clear = btn("Clear", "selection-clear"; compact = true, title = "Select nothing")
    track!(st, on(_ -> select!(st, NoSelection()), clear.value))
    note = map(session, st.selection_status) do s
        s === :absent ? "Not in the run at this time" : s === :moved ? "Moved since it was selected" : ""
    end
    return section(
        "Selection",
        DOM.pre(st.selection_text; class = "si-pre", dataSiRole = "selection", dataStatus = map(string, session, st.selection_status)),
        row(DOM.div(note; class = "si-msg si-msg-warn si-grow", dataSiRole = "selection-state"), clear; nowrap = true),
    )
end

const _COPY_JS = js"""
event => {
    const button = event.currentTarget;
    const sec = button.closest('.si-section');
    const pre = sec ? sec.querySelector('[data-si-role="export-code"]') : null;
    const txt = pre ? pre.innerText : '';
    const say = (text, state, ms) => { button.dataset.copied = state; button.innerText = text; clearTimeout(button.siTimer); button.siTimer = setTimeout(() => { button.innerText = 'Copy'; }, ms); };
    if (!txt.trim()) { say('Nothing to copy', '0', 1500); return; }
    const done = () => say('Copied', '1', 1500);
    // the text stays selected, so the keyboard still copies it where a page may not
    const fallback = () => {
        let ok = false;
        try {
            const r = document.createRange(); r.selectNodeContents(pre); const s = window.getSelection(); s.removeAllRanges(); s.addRange(r);
            ok = document.execCommand('copy');
        } catch (e) { }
        ok ? done() : say('Not copied: press Ctrl+C', '0', 6000);
    };
    try {
        if (navigator.clipboard && window.isSecureContext) { navigator.clipboard.writeText(txt).then(done).catch(fallback); }
        else { fallback(); }
    } catch (e) { fallback(); }
}
"""

function export_section(session, st::SessionState, ctrl = nothing)
    exp = btn("Export Script", "export")
    whole = btn("Export Workspace", "export-workspace"; title = "Code for all runs and this arrangement of plots")
    patch = btn("Parameter Patch", "export-patch")
    copyb = DOM.button("Copy"; style = button_style(; compact = true), dataSiRole = "copy", onclick = _COPY_JS, ariaLive = "polite")
    code = Observable("")
    stale = Observable("")
    # anything the exported text depends on: once it changes, say the text is out of date
    deps = Any[st.cursor, st.data_version, st.expr_version, st.view_version, st.items_version, st.plots_version, st.selected_plot]
    ctrl === nothing || push!(deps, ctrl.param_version)
    push!(deps, st.selection)
    for o in deps
        track!(
            st, on(o) do _
                (isempty(code[]) || !isempty(stale[])) && return nothing
                stale[] = "Out of date: the view changed since this export. Press the button again to update it."
                nothing
            end
        )
    end
    track!(st, on(_ -> (stale[] = ""; nothing), code))
    for (button, make) in ((exp, () -> export_item(st)), (whole, () -> export_workspace(st)), (patch, () -> "p_patch = " * export_parameter_patch(st)))
        track!(
            st, on(button.value) do _
                code[] = try
                    make()
                catch e
                    e isa InterruptException && rethrow()
                    "# export failed: " * short_error(e)
                end
                nothing
            end
        )
    end
    pre = DOM.pre(code; class = "si-pre", dataSiRole = "export-code")
    Bonito.onjs(session, code, js"""(v) => { if (v) { $(pre).scrollIntoView({block: 'nearest'}); } }""")
    return fold_section("Export", row(exp, whole, patch, copyb), message(stale; kind = "warn", role = "export-stale"), pre)
end
