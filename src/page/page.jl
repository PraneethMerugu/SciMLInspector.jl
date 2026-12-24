# The whole page of one session.

"""
    render_inspector(session, parts, opts; guest = false) -> DOM node

Build the inspector DOM for one Bonito session from that session's own parts. As a `guest` it is one element
among others in the page of someone else.
"""
function render_inspector(session, parts, opts; guest::Bool = false)
    st = parts.state
    ctrl = parts.controller
    a = st.adapter
    base_theme = InspectorTheme(opts.theme)
    book = guest && opts.follow_theme ? host_book(session) : nothing
    book === nothing || (st.theme[] = book_theme(book))
    toggle_label(t) = is_dark(other_theme(t, base_theme)) ? "☾ Dark" : "☀ Light"
    theme_btn = btn(toggle_label(st.theme[]), "theme"; compact = true, title = "Toggle light/dark theme")
    show_theme!(pick) = run_ui_task!(st) do
        st.theme[] = pick()
        theme_btn.content[] = toggle_label(st.theme[])
    end
    track!(st, on(_ -> (show_theme!(() -> other_theme(st.theme[], base_theme)); nothing), theme_btn.value))
    header_items = Any[DOM.div(opts.title; class = "si-title", dataSiRole = "title")]
    if ctrl !== nothing
        Threads.atomic_add!(ctrl.clients, 1)
        pill = DOM.span(
            map(status_label, session, ctrl.status);
            class = "si-pill", dataSiRole = "status", dataState = map(string, session, ctrl.status),
            dataSiTick = map(string, session, ctrl.render_tick), dataSiAcked = map(string, session, ctrl.ack_tick),
        )
        # invariant 5: only plain Ints cross the socket; ack after the browser painted. Browsers do not paint
        # an iframe that is scrolled out of view: there the run goes on without waiting for a frame. A view that
        # was taken out of the page while its session lives on (a deleted notebook cell) answers -1
        Bonito.onjs(
            session, ctrl.render_tick, js"""(() => {
                let root = null, seen = true;
                return seq => {
                    if (!root) {
                        root = $(pill)?.closest('.si-root');
                        if (root) new IntersectionObserver(es => { seen = es[es.length - 1].isIntersecting; }).observe(root);
                    }
                    if (root && !root.isConnected) { $(ctrl.ack_tick).notify(-1); return; }
                    let done = false;
                    const ack = () => { if (!done) { done = true; $(ctrl.ack_tick).notify(seq); } };
                    window.requestAnimationFrame(ack);
                    setTimeout(ack, seen ? 500 : 0);
                };
            })()"""
        )
        track!(st, on(seq -> (seq < 0 && pause!(ctrl); nothing), ctrl.ack_tick))
        push!(header_items, pill)
    end
    push!(header_items, DOM.span(st.status_text; class = "si-label", dataSiRole = "status-text"), theme_btn)
    header = DOM.div(header_items...; class = "si-header")

    # the width follows the container (never wider than a requested width); the height follows the number of rows
    plots = render_plots(session, st, opts.width)
    sections = Any[]
    ctrl === nothing ? push!(sections, playback_section(session, st)) : push!(sections, live_section(session, st, ctrl), live_clock_section(session, st))
    push!(sections, items_section(session, st, ctrl))
    push!(sections, parameter_section(session, st, ctrl; binds = opts.binds, set_bind = opts.set_bind))
    push!(sections, plots.settings)
    push!(sections, selection_section(session, st))
    push!(sections, expression_section(session, st))
    push!(sections, model_section(session, st))
    push!(sections, diagnostics_section(session, st))
    push!(sections, export_section(session, st, ctrl))
    sidebar = DOM.div(filter(!isnothing, sections)...; class = "si-sidebar")
    root = DOM.div(
        DOM.style(inspector_css(unique([base_theme, other_theme(base_theme), _DARK, _LIGHT]))),
        (guest ? () : (DOM.link(; rel = "icon", href = favicon_data_uri()),))...,       # the page has its own
        header,
        DOM.div(plots.stage, sidebar; class = "si-main"),
        bottom_bar(session, st, ctrl);
        class = "si-root",
        dataTheme = map(t -> String(t.name), session, st.theme),
        dataSiLive = ctrl === nothing ? "0" : "1",
        dataSiAdapter = string(nameof(typeof(a))),
        dataSiDataVersion = map(string, session, st.data_version),
    )
    book === nothing || follow_book_theme!(t -> show_theme!(() -> t), session, st, root)
    own_page!(plots.show_figure!, session, st, root; fill = opts.width === nothing)
    keep_focus!(session, root)
    return root
end

# The controls that must stay in reach on a narrow page, where the sidebar lies below the plots.
function bottom_bar(session, st::SessionState, ctrl::Union{Nothing, LiveController})
    frame_count(st.adapter) > 1 || ctrl !== nothing || return nothing
    press = Observable("")
    track!(st, on(p -> _bar_action!(st, ctrl, p), press))
    button(text, action, name) = DOM.button(text; class = "si-chip si-bar-button", dataSiRole = "bar-$action", dataSiBarAction = action, ariaLabel = name)
    buttons = ctrl === nothing ? (button("◀", "prev", "Previous frame"), button("▶", "next", "Next frame")) :
        (button(map(_ -> _play_label(ctrl), session, ctrl.status), "play", "Play or pause"), button("Step", "step", "Step"))
    onclick = js"""event => {
        const b = event.target.closest('[data-si-bar-action]');
        if (b) { $(press).notify(b.dataset.siBarAction); }
    }"""
    return DOM.div(buttons..., DOM.span(st.status_text; class = "si-label si-grow", dataSiRole = "bar-time"); class = "si-bar", dataSiRole = "bar", onclick)
end

function _bar_action!(st::SessionState, ctrl::Union{Nothing, LiveController}, action::AbstractString)
    action in ("prev", "next") && return step_cursor!(st, action == "next" ? 1 : -1)
    ctrl === nothing && return nothing
    try
        ctrl.message[] = ""
        action == "play" ? press_play!(ctrl) : press_step!(ctrl)
    catch e
        e isa InterruptException && rethrow()
        ctrl.last_error[] = short_error(e)
    end
    return nothing
end

# Rows and buttons are rebuilt or hidden by what they do, which would leave the keyboard at the top of the page. The focus
# goes to the control that took the place of the last one, else to the nearest that is left.
function keep_focus!(session, root)
    Bonito.onload(
        session, root, js"""root => {
            let last = null, timer = 0;
            const shown = e => e.getClientRects().length > 0 && !e.matches(':disabled');
            const rows = () => [...root.querySelectorAll('.si-item')];
            const pick = selector => [...root.querySelectorAll(selector)].find(shown);
            const lost = () => document.hasFocus() && (document.activeElement === document.body || (root.contains(document.activeElement) && !shown(document.activeElement)));
            const drop = e => { if (!root.isConnected) { document.removeEventListener('pointerdown', drop, true); } last = null; };
            root.addEventListener('focusin', e => {
                const role = e.target.dataset.siRole?.replace(/^item-name-/, 'item-rename-');      // the field of a name comes from its button
                last = role ? {role, row: rows().indexOf(e.target.closest('.si-item')), tries: 0} : null;
            });
            root.addEventListener('focusout', e => { if (e.relatedTarget && !root.contains(e.relatedTarget)) { last = null; } });
            root.addEventListener('keydown', e => { if (e.key === 'Tab') { last = null; } }, true);
            document.addEventListener('pointerdown', drop, true);
            const nearest = () => {
                if (last.role.startsWith('solve-')) { return pick('[data-si-role="solve-status"]'); }
                if (last.role.startsWith('plot-')) { return pick('[data-si-role="plot-add"] button'); }
                const left = rows();
                return last.row < 0 || left.length === 0 ? null : [...left[Math.min(last.row, left.length - 1)].querySelectorAll('button')].find(shown);
            };
            const look = () => {
                timer = 0;
                if (!last || !lost()) { return; }
                let to = pick('[data-si-role="' + CSS.escape(last.role) + '"]');
                if (!to && last.tries++ < 5) { timer = setTimeout(look, 100); return; }
                to = to || nearest();
                if (to) { to.focus({preventScroll: true}); } else { last = null; }
            };
            new MutationObserver(() => { if (last && !timer && lost()) { timer = setTimeout(look, 30); } }).observe(
                root, {childList: true, subtree: true, attributes: true, attributeFilter: ['data-state', 'data-edited', 'data-check', 'disabled']}
            );
        }"""
    )
    return nothing
end

# On a page that holds nothing but the view: no margin, the language of the interface, and (with `fill`) plots as
# high as the window allows. Inside a notebook, also in an iframe whose height follows the content, nothing changes.
# Every page reports the width of its plots and the height there is for them (0: no wish) once it is laid out, and
# `show_figure!` is called when the plots have that size.
function own_page!(show_figure!, session, st::SessionState, root; fill::Bool)
    room, least = Observable{Any}((0, 0)), st.min_height
    shown = false
    track!(
        st, on(room) do (w, h)
            h = max(least, round(Int, h))
            shown && abs(h - st.min_height) <= 2 && return nothing
            run_ui_task!(st) do
                try
                    shown ? (st.min_height = h; _place_plots!(st)) : _size_figure!(st, round(Int, w), h)
                finally
                    shown = true
                    show_figure!()
                end
            end
            nothing
        end
    )
    # without a page that could answer
    Bonito.root_session(session).connection isa Bonito.NoConnection && show_figure!()
    Bonito.onload(
        session, root, js"""root => {
            const stage = root.querySelector('.si-stage'), plots = root.querySelector('.si-canvas');
            const report = h => $(room).notify([stage.getBoundingClientRect().width, h]);
            if (window.parent !== window) { report(0); return; }
            for (let e = root; e !== document.body; e = e.parentElement) {
                if (!e || [...e.parentElement.children].some(c => c !== e && c.offsetHeight > 0)) { report(0); return; }
            }
            root.dataset.siPage = '1';
            document.documentElement.lang = 'en';
            const paint = () => { document.body.style.margin = '0'; document.body.style.background = getComputedStyle(root).backgroundColor; };
            paint();
            new MutationObserver(paint).observe(root, {attributes: true, attributeFilter: ['data-theme']});
            if (!$(fill)) { report(0); return; }
            let timer = 0, last = -1;
            // what is left of the window beside everything but the stage, so the result does not depend on its height
            const measure = () => {
                if (!stage.isConnected) { window.removeEventListener('resize', later); return; }
                const beside = getComputedStyle(root.querySelector('.si-main')).flexWrap === 'nowrap';
                const rest = plots.getBoundingClientRect().height - stage.getBoundingClientRect().height;
                const h = beside ? Math.floor(window.innerHeight - (plots.getBoundingClientRect().top + window.scrollY) - rest - parseFloat(getComputedStyle(root).paddingBottom)) : 0;
                if (last < 0 || Math.abs(h - last) > 2) { last = Math.max(h, 0); report(last); }
            };
            const later = () => { clearTimeout(timer); timer = setTimeout(measure, 150); };
            window.addEventListener('resize', later);
            measure();
        }"""
    )
    return nothing
end
