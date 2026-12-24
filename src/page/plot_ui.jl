# DOM of the plots: the figure with a header over each plot, the "Add plot" bar, and the settings of the
# selected plot in the sidebar.

"""
    render_plots(session, state, width) -> (; stage, settings, show_figure!)

The plots are at most `width` pixels wide (`nothing`: as wide as the page allows). `stage` holds the figure, the headers laid over it and the add bar; `settings` is the sidebar section.
Headers and settings are rebuilt when a plot is added, removed, replaced or moved; everything else
updates in place.
"""
function render_plots(session, st::SessionState, width::Union{Nothing, Integer})
    controls = Observable{Any}(_plot_controls(session, st))
    track!(st, on(_ -> (controls[] = _plot_controls(session, st); nothing), st.plots_version))
    action, problem, busy = Observable(""), Observable(""), Observable("")
    track!(st, on(s -> plot_action!(st, s, problem, busy), action))
    # one listener for all headers: they come and go
    onclick = js"""event => {
        const b = event.target.closest('[data-si-plot-action]');
        if (b && b.getAttribute('aria-disabled') !== 'true') { $(action).notify(b.dataset.siPlotAction); }
    }"""
    onchange = js"""event => {
        const s = event.target.closest('select[data-si-plot-select]');
        if (s) { $(action).notify(s.dataset.siPlotSelect + ':' + s.value); }
    }"""
    what = map(_ -> "Plots: " * join(("$k $(plot_label(ps.kind))" for (k, ps) in enumerate(st.plots)), ", "), session, st.plots_version)
    # The figure comes when the page has said how large it will be (`own_page!`). Drawn earlier, it would be laid out twice, and
    # while the server is busy the page shows the new place of the data with the old one of the axes.
    drawing = Observable{Any}(nothing)
    show_figure!() = drawing[] === nothing && (drawing[] = DOM.div(WGLMakie.WithConfig(st.figure; resize_to = :parent); class = "si-drawing"); nothing)
    figure = DOM.div(drawing; class = "si-figure", dataSiRole = "canvas")
    # The canvas takes every key and every turn of the wheel for itself. It only needs the wheel with Ctrl held
    # (zoom), and the keys that Makie's axes use; the rest is left to the page, so Tab leaves the plots and the
    # wheel scrolls.
    Bonito.onload(
        session, figure, js"""el => {
            el.addEventListener('wheel', e => { if (!(e.ctrlKey || e.metaKey)) { e.stopPropagation(); } }, {capture: true, passive: true});
            el.addEventListener('keydown', e => { if (!['x', 'y', 'control', 'shift', 'alt', 'meta'].includes(e.key.toLowerCase())) { e.stopPropagation(); } }, {capture: true});
            const what = $(what);
            const name = () => { const c = el.querySelector('canvas'); if (c) { c.setAttribute('aria-label', what.value); c.setAttribute('role', 'img'); } else { setTimeout(name, 200); } };
            what.on(name);
            name();
        }"""
    )
    stage = DOM.div(
        DOM.div(
            figure, map(c -> c.headers, session, controls);
            # while a plot is being made its neighbors have moved but the headers have not: dimmed
            class = "si-stage", dataBusy = map(s -> isempty(s) ? "0" : "1", session, busy), style = map(h -> "height:$(h)px", session, st.figure_height),
        ),
        map(c -> c.add, session, controls),
        message(busy; role = "plot-busy"), message(problem; kind = "error", role = "plot-message");
        class = "si-canvas", style = width === nothing ? "" : "flex:0 1 $(width)px;max-width:$(width)px", onclick, onchange,
    )
    settings = section("Plot settings", map(c -> c.settings, session, controls); role = "plot-settings")
    return (; stage, settings, show_figure!)
end

# Build headers, add bar and settings from the current plots, replacing the listeners of the last build.
function _plot_controls(session, st::SessionState)
    for ps in st.plots
        foreach(off, ps.ui_observers)
        empty!(ps.ui_observers)
    end
    cells, weights, _ = layout_cells(st.layout, length(st.plots); st.narrow)
    ncols = maximum(c -> last(c.cols), cells)
    grid = join(
        [
            "padding:$(FIGURE_PADDING)px", "gap:$(PLOT_GAP)px", "grid-template-columns:repeat($ncols,minmax(0,1fr))",
            # shares below 1fr in total would leave the rest of the height empty
            "grid-template-rows:" * join(("minmax(0,$(w / minimum(weights))fr)" for w in weights), " "),
        ], ";"
    )
    headers = DOM.div([_plot_header(ps, c) for (ps, c) in zip(st.plots, cells)]...; class = "si-plot-grid", style = grid, dataSiRole = "plots", dataLayout = String(st.layout))
    settings = DOM.div([_plot_settings(session, ps) for ps in st.plots]...)
    return (; headers, settings, add = _add_bar(st))
end

track_ui!(ps::PlotState, obs) = (push!(ps.ui_observers, obs); obs)

# An observable computed from others that lives until the controls of the plot are rebuilt.
function ui_map(f, ps::PlotState, obs::Observable...)
    out = Observable(f(map(o -> o[], obs)...))
    append!(ps.ui_observers, onany((xs...) -> (v = f(xs...); isequal(out[], v) || (out[] = v); nothing), obs...))
    return out
end

function _kind_option(S, a::AbstractRunAdapter, selected::Bool)
    av = plot_availability(S, a)
    return DOM.option(av.ok ? plot_label(S) : "$(plot_label(S)): $(av.reason)"; value = String(plot_id(S)), selected, disabled = !av.ok)
end

function _plot_header(ps::PlotState, cell::PlotCell)
    st, k = ps.session, plot_index(ps)
    kinds = plot_kinds(st.adapter)
    listed = ps.kind in kinds ? kinds : [ps.kind; kinds]     # a plugin plot given in code
    link(rule, sign, what) = begin
        on_ = ui_map((_, _) -> has_link(ps, typeof(rule)), ps, ps.links, st.view_version)
        av = ui_map(_ -> link_availability(rule, ps.canvas), ps, st.view_version)
        DOM.button(
            icon(sign), icon(map(o -> o ? "linked" : "unlinked", on_)); class = "si-chip", dataSiRole = "plot-link-$what-$k", dataSiPlotAction = "link:$k:$what",
            ariaPressed = map(string, on_), ariaDisabled = map(a -> string(!a.ok), av), ariaLabel = "Share the $what of plot $k with the other plots",
            title = map((o, a) -> !a.ok ? "Nothing to share: this plot $(a.reason)" : o ? "Shares the $what with the other plots. Click to give this plot its own." : "Has its own $what. Click to share it again.", on_, av),
        )
    end
    remove = length(st.plots) > 1 ? (DOM.button("✕"; class = "si-chip", dataSiRole = "plot-remove-$k", dataSiPlotAction = "remove:$k", ariaLabel = "Remove plot $k", title = "Remove this plot"),) : ()
    head = DOM.div(
        DOM.b(string(k)),
        DOM.select(
            [_kind_option(S, st.adapter, S === ps.kind) for S in listed]...;
            class = "si-plot-type", dataSiRole = "plot-type-$k", dataSiPlotSelect = "type:$k", ariaLabel = "Type of plot $k",
        ),
        DOM.div(plot_legend(ps); class = "si-plot-legend"),
        DOM.button("Fit"; class = "si-chip", dataSiRole = "plot-fit-$k", dataSiPlotAction = "fit:$k", ariaLabel = "Show all data in plot $k", title = "Show all data again. Zoom with Ctrl + wheel or by dragging a box, move with the right button."),
        link(ShareCursor(), "clock", "cursor"), link(ShareSelection(), "target", "selection"), remove...;
        class = "si-plot-head", style = ui_map(_ -> "height:$(_header_height(ps))px", ps, ps.legend_lines),
        dataBelow = ui_map(n -> n > 0 ? "1" : "0", ps, ps.legend_lines), dataSiRole = "plot-head-$k", dataSiPlotAction = "select:$k",
    )
    return DOM.div(
        head; class = "si-plot", dataSiRole = "plot-$k", dataKind = String(plot_id(ps.kind)),
        dataSelected = ui_map(j -> j == plot_index(ps) ? "1" : "0", ps, st.selected_plot),
        dataEncoding = ui_map(e -> String(e.id), ps, ps.encoding),
        style = "grid-row:$(first(cell.rows)) / $(last(cell.rows) + 1);grid-column:$(first(cell.cols)) / $(last(cell.cols) + 1)",
    )
end

"""
    legend_items(canvas, plot) -> Vector{Tuple{String, String, String}}

(color, label, tooltip) of what the header of a plot lists. Default: the other runs it shows.
"""
legend_items(c::AbstractDomainCanvas, ps::PlotState) = _other_runs(c, ps)

const LegendItem = Tuple{String, String, String}

# The other runs a plot shows, in their colors.
function _other_runs(c::AbstractDomainCanvas, ps::PlotState)
    st = ps.session
    if !accepts_overlays(c)
        b = base_id(st)
        is_ghost(st, b) && is_visible(st, b) || return LegendItem[]
        return LegendItem[("transparent", "original not drawn", "This plot shows one run at a time, now the edited one. Make a second plot or keep the run to switch between them.")]
    end
    return LegendItem[(shown_color(ps, it), item_label(it) * _ghost_note(st, item_id(it)), item_source_line(it)) for it in overlay_items(ps)]
end
_ghost_note(st::SessionState, id::Symbol) = !is_ghost(st, id) ? "" : is_trial(st, id) ? " (faint)" : ", original (faint)"

# Where a color is a run, the active one is listed, too.
function legend_items(c::StepSizeCanvas, ps::PlotState)
    others = _other_runs(c, ps)
    isempty(others) && return others
    st = ps.session
    it, th = active_item(st), st.theme[]
    color = isempty(compared_items(ps)) ? th.series[1] : item_color(st.appearances[item_id(it)], th)
    return pushfirst!(others, (color, item_label(it), "The active run, with the marks of its events and rejected steps."))
end

function legend_items(c::PhasePortraitCanvas, ps::PlotState)
    others = _other_runs(c, ps)
    isempty(others) && return others
    st = ps.session
    it = active_item(st)
    enc = _shown_encoding(ps, ps.encoding[])
    how = enc.id === :run ? "" : ", colored by $(replace(enc.label, "Color: " => ""))"
    return pushfirst!(others, (item_color(st.appearances[item_id(it)], st.theme[]), item_label(it) * how, "The active run. Its marker has this color."))
end

function legend_items(c::TimeseriesCanvas, ps::PlotState)
    st, th, sel = ps.session, ps.session.theme[], ps.selection[]
    shown = c.series[][1:min(end, TS_SLOTS)]
    others = _other_runs(c, ps)
    items = LegendItem[(th.series[mod1(k, length(th.series))], d.label, symbol_tooltip(d)) for (k, d) in enumerate(shown)]
    if isempty(compared_items(ps))
        # the ghost has the faint colors of the variables: show the first
        append!(items, (ghost_color(th.series[1], th), text, tip) for (_, text, tip) in others)
    else
        # several runs: the color is the run, the line pattern the variable
        it = active_item(st)
        items = LegendItem[(item_color(st.appearances[item_id(it)], th), item_label(it), "The active run, with thicker lines."); others]
        push!(items, ("transparent", length(shown) == 1 ? only(shown).label : join(("$(last(run_pattern(k))) $(d.label)" for (k, d) in enumerate(shown)), "   "), "What the lines are, in every run."))
    end
    st.compiled_expr === nothing || push!(items, (th.accent, "expr: " * st.compiled_expr.source, ""))
    id = has_link(ps, SelectionAsSeries) ? selection_item(sel) : nothing
    ser = id === nothing ? nothing : selection_series(sel, run_adapter(find_item(st, id)))
    ser === nothing || push!(items, (th.series[mod1(PICK_SLOT, length(th.series))], "selected: $(item_label(find_item(st, id))) " * ser.label, ""))
    return items
end

"""
    plot_legend(plot)

DOM node for the header of a plot. Default: nothing.
"""
function plot_legend(ps::PlotState; role::AbstractString = "plot-legend-$(plot_index(ps))")
    c, st = ps.canvas, ps.session
    own = c isa TimeseriesCanvas ? (c.series,) : ()
    items = ui_map((_...) -> legend_items(c, ps), ps, own..., st.theme, st.expr_version, st.items_version, st.active_item, st.view_version, ps.selection, ps.links, ps.encoding)
    track_ui!(ps, on(_ -> _fit_legend!(ps), items))
    _fit_legend!(ps)
    return ui_map(ps, items) do shown
        isempty(shown) && return DOM.div(; class = "si-legend", dataSiRole = role)
        # very long lists are cut off: the tooltip has all of it
        whole = join((text for (_, text, _) in shown), "  ·  ")
        DOM.div(
            (DOM.span(DOM.span(""; class = "si-swatch", style = "background:$color"), text; title = isempty(tip) ? whole : "$text: $tip\n$whole") for (color, text, tip) in shown)...;
            class = "si-legend", dataSiRole = role, title = whole,
        )
    end
end

function _add_bar(st::SessionState)
    n = length(st.plots)
    full = n >= MAX_PLOTS
    kinds = plot_kinds(st.adapter)
    length(kinds) == 1 && n == 1 && return DOM.div()        # nothing to choose from
    buttons = map(kinds) do S
        av = plot_availability(S, st.adapter)
        off_ = full || !av.ok
        DOM.button(
            plot_label(S); class = "si-chip", dataSiRole = "plot-add-$(plot_id(S))", dataSiPlotAction = "add:$(plot_id(S))",
            ariaDisabled = string(off_), title = full ? "At most $MAX_PLOTS plots" : av.ok ? "Add this plot" : "$(plot_label(S)) $(av.reason)",
        )
    end
    why = full ? ["up to $MAX_PLOTS plots"] : ["$(plot_label(S)) $(plot_availability(S, st.adapter).reason)" for S in kinds if !plot_availability(S, st.adapter).ok]
    layout = n == 1 ? () : (
            DOM.select(
                [DOM.option(LAYOUT_LABELS[l]; value = String(l), selected = l === st.layout) for l in layout_options(n)]...;
                class = "si-plot-type", dataSiRole = "plot-layout", dataSiPlotSelect = "layout:0", ariaLabel = "Layout of the plots",
            ),
        )
    return DOM.div(
        DOM.b("＋ Add plot"), buttons..., DOM.span(join(why, " · "); class = "si-label si-wrap"), DOM.div(; class = "si-grow"), layout...,
        DOM.button("Reset plots"; class = "si-chip", dataSiRole = "plot-reset", dataSiPlotAction = "reset", title = "Back to the plots this view was opened with");
        class = "si-add", dataSiRole = "plot-add",
    )
end

"""
    plot_action!(state, action, problem::Observable{String}, busy::Observable{String})

Do what a header or the add bar asks for: `"select:2"`, `"type:1:phase"`, `"link:1:cursor"`,
`"fit:1"`, `"remove:2"`, `"add:field"`, `"layout:0:grid"`, `"reset"`. Errors go to `problem`; `busy` says that
work is under way, because the first new plot of a Julia session takes seconds to compile.
"""
function plot_action!(st::SessionState, action::AbstractString, problem::Observable{String}, busy::Observable{String} = Observable(""))
    parts = split(action, ':')
    verb, slot, arg = parts[1], something(tryparse(Int, get(parts, 2, "")), 0), get(parts, 3, "")
    if verb == "select"
        checkbounds(Bool, st.plots, slot) && st.selected_plot[] != slot && (st.selected_plot[] = slot)
        return nothing
    elseif verb == "fit"
        checkbounds(Bool, st.plots, slot) && fit_view!(st.plots[slot])
        return nothing
    elseif verb == "link"
        checkbounds(Bool, st.plots, slot) || return nothing
        ps = st.plots[slot]
        rule = arg == "cursor" ? ShareCursor() : arg == "selection" ? ShareSelection() : SelectionAsSeries()
        try
            set_link!(ps, rule, !has_link(ps, typeof(rule)))
        catch e
            e isa InterruptException && rethrow()
            problem[] = short_error(e)
        end
        return nothing
    end
    kind(id) = plot_kinds(st.adapter)[findfirst(S -> String(plot_id(S)) == id, plot_kinds(st.adapter))]
    # these create or move Makie blocks: run them off the websocket handler
    busy[] = "Working…"
    run_ui_task!(st; on_error = e -> (busy[] = ""; problem[] = short_error(e); st.plots_version[] += 1)) do
        sleep(0.02)          # the page says that work is under way before compiling blocks this thread
        verb == "add" ? add_plot!(st, kind(parts[2])()) :
            verb == "type" ? replace_plot!(st, slot, kind(arg)()) :
            verb == "remove" ? remove_plot!(st, slot) :
            verb == "layout" ? set_layout!(st, Symbol(arg)) :
            verb == "reset" ? reset_plots!(st) : nothing
        busy[] = ""
        isempty(problem[]) || (problem[] = "")
    end
    return nothing
end

"""
    fit_view!(plot)

Show all data of a plot again, after zooming or moving its axes.
"""
function fit_view!(ps::PlotState)
    for ax in canvas_axes(ps.canvas)
        ax isa Union{Makie.Axis, Makie.Axis3} || continue
        ax isa Makie.Axis3 && (ax.zoom_mult[] = 1.0)
        Makie.reset_limits!(ax)
    end
    return nothing
end

# --- settings -------------------------------------------------------------------------------

function _plot_settings(session, ps::PlotState)
    st, k = ps.session, plot_index(ps)
    before = length(ps.observers)
    nodes = Any[]
    push!(nodes, _encoding_control(ps, k))
    append!(nodes, canvas_controls(ps.canvas, ps, session))
    append!(nodes, _tool_control(ps, k))
    # listeners the controls registered with `track!(plot, …)` go with the next rebuild
    append!(ps.ui_observers, splice!(ps.observers, (before + 1):length(ps.observers)))
    own = ui_map((_, _, _, _) -> own_values(ps), ps, st.view_version, ps.links, ps.cursor, ps.selection)
    return DOM.div(
        DOM.div(DOM.b(string(k)), " ", plot_label(ps.kind); class = "si-label"), filter(!isnothing, nodes)...,
        message(own; role = "plot-own-$k"), message(ps.message; kind = "error", role = "plot-error-$k");
        class = "si-plot-settings", dataSiRole = "plot-settings-$k", dataSelected = ui_map(j -> j == plot_index(ps) ? "1" : "0", ps, st.selected_plot),
    )
end

function _encoding_control(ps::PlotState, k::Int)
    encs = available_encodings(ps.canvas, ps.session.adapter)
    length(encs) > 1 || return nothing
    dd = dropdown([e.label for e in encs], "plot-encoding-$k"; name = "Encoding of plot $k", index = something(findfirst(==(ps.encoding[]), encs), 1))
    track!(
        ps, on(dd.option_index) do i
            (1 <= i <= length(encs)) && encs[i] != ps.encoding[] || return nothing
            run_ui_task!(ps.session) do
                encs[i] == ps.encoding[] && return nothing
                old = ps.encoding[]
                try
                    set_encoding!(ps, encs[i])
                    ps.message[] = ""
                catch e
                    e isa InterruptException && rethrow()
                    ps.message[] = short_error(e)
                    ps.encoding[] == old || attempt(() -> set_encoding!(ps, old), nothing, "going back to the old colors")
                    j = findfirst(==(ps.encoding[]), encs)
                    j === nothing || (dd.option_index[] = j)
                end
                nothing
            end
            nothing
        end
    )
    # keep the dropdown in sync when the encoding changes server-side (e.g. fallback)
    track!(
        ps, on(ps.encoding) do e
            j = findfirst(==(e), encs)
            (j === nothing || dd.option_index[] == j) || (dd.option_index[] = j)
            nothing
        end
    )
    return row(label("Encoding"), grow(dd); nowrap = true)
end

function _tool_control(ps::PlotState, k::Int)
    st = ps.session
    tools = st.on_click === nothing ? AbstractClickTool[InspectTool()] : available_tools(ps.canvas, st.adapter)
    length(tools) > 1 || return Any[]
    cur = something(findfirst(==(ps.tool[]), tools), 1)
    dd = dropdown([tool_label(t) for t in tools], "tool-$k"; name = "Click tool of plot $k", index = cur)
    track!(ps, on(i -> (1 <= i <= length(tools) && (ps.tool[] = tools[i]); nothing), dd.option_index))
    # why the chosen tool would do nothing right now (for example in a 3-D projection)
    note = ui_map(ps, ps.tool, st.view_version, st.active_item) do tool, _, _
        av = tool_applies(tool, ps.canvas, active_item(st))
        av.ok ? "" : "$(tool_label(tool)) $(av.reason)"
    end
    return Any[row(label("Click tool"), grow(dd); nowrap = true), message(note; kind = "warn", role = "tool-note-$k")]
end

function canvas_controls(c::PhasePortraitCanvas, ps::PlotState, session)
    opts = c.projection_options
    length(opts) > 1 || return Any[]
    cur = findfirst(o -> o == c.projection, opts)
    dd = dropdown([projection_label(o) for o in opts], "plot-axes-$(plot_index(ps))"; name = "Axes of plot $(plot_index(ps))", index = something(cur, 1))
    track!(
        ps, on(dd.option_index) do i
            (1 <= i <= length(opts)) && opts[i] != c.projection || return nothing
            # a 2-D <-> 3-D switch creates new Makie blocks: run off the websocket handler
            run_ui_task!(() -> set_projection!(c, ps, opts[i]), ps.session)
            nothing
        end
    )
    return Any[row(label("Axes"), grow(dd); nowrap = true)]
end

function canvas_controls(c::FieldSliceCanvas, ps::PlotState, session)
    k, out = plot_index(ps), Any[]
    modes = [(:global, "whole run"), (:frame, "current frame"), (:fixed_t0, "first frame")]
    if c.mode !== :kymograph
        rdd = dropdown([m[2] for m in modes], "plot-range-$k"; name = "Color range of plot $k", index = something(findfirst(m -> m[1] === _range_mode(c, ps.session.adapter), modes), 1))
        track!(ps, on(i -> (1 <= i <= 3 && set_range_mode!(c, ps, modes[i][1]); nothing), rdd.option_index))
        push!(out, row(label("Color range"), grow(rdd); nowrap = true))
    end
    cdd = dropdown(["low to high", "centered on zero"], "plot-colors-$k"; name = "Colors of plot $k", index = c.diverging ? 2 : 1)
    track!(ps, on(i -> (1 <= i <= 2 && set_diverging!(c, ps, i == 2); nothing), cdd.option_index))
    # differences are centered anyway; amounts and classes have no sign
    hidden = ui_map(e -> !_has_sign(e.id) || e.id === :delta_t0 ? "display:none" : "", ps, ps.encoding)
    push!(out, DOM.div(row(label("Colors"), grow(cdd); nowrap = true); style = hidden))
    c.mode === :slice || return out
    add = dropdown(["axis 1", "axis 2", "axis 3"], "plot-slice-axis-$k"; name = "Slice of plot $k along", index = c.slice_axis)
    isl = slider(collect(1:c.dims[c.slice_axis]), "plot-slice-$k"; name = "Slice of plot $k", value = c.slice_index)
    lbl = Observable("slice $(c.slice_index)/$(c.dims[c.slice_axis])")
    track!(
        ps, on(add.option_index) do ax
            (1 <= ax <= 3) || return nothing
            mid = cld(c.dims[ax], 2)
            isl.values[] = collect(1:c.dims[ax])
            isl.index[] = mid
            set_slice!(c, ps, ax, mid)
            lbl[] = "slice $mid/$(c.dims[ax])"
            nothing
        end
    )
    track!(
        ps, on(isl.index) do i
            i == c.slice_index && return nothing
            set_slice!(c, ps, c.slice_axis, i)
            lbl[] = "slice $(c.slice_index)/$(c.dims[c.slice_axis])"
            nothing
        end
    )
    push!(out, row(label("Slice"), grow(add); nowrap = true), row(label(lbl), grow(isl); nowrap = true))
    return out
end

function _series_options(a::AbstractRunAdapter, single::Bool)
    cat = inspectable_symbols(a)
    opts = Tuple{String, Vector{SymbolDescriptor}}[]
    if !single
        push!(opts, ("Default", default_series(a)))
        is_field(a) && push!(opts, ("Only the selection", SymbolDescriptor[]))
        states, obsd = filter(d -> d.kind === :state, cat), filter(d -> d.kind === :observed, cat)
        length(states) > 1 && push!(opts, ("All states", states[1:min(end, TS_SLOTS)]))
        isempty(obsd) || push!(opts, ("All observed", obsd[1:min(end, TS_SLOTS)]))
    end
    for d in cat
        d.kind in (:state, :observed, :derived, :metric) || (a isa IntegratorAdapter && d.kind === :parameter) || continue
        push!(opts, (d.label, [d]))
    end
    return opts
end

function _series_control(c, ps::PlotState; single::Bool)
    opts = _series_options(ps.session.adapter, single)
    cur = findfirst(o -> o[2] == c.series[], opts)
    cur === nothing && (push!(opts, (join((d.label for d in c.series[]), ", "), c.series[])); cur = length(opts))
    dd = dropdown([o[1] for o in opts], "plot-series-$(plot_index(ps))"; name = "Series of plot $(plot_index(ps))", index = cur)
    track!(ps, on(i -> (1 <= i <= length(opts) && opts[i][2] != c.series[] && set_series!(ps, opts[i][2]); nothing), dd.option_index))
    return row(label("Series"), grow(dd); nowrap = true)
end

function canvas_controls(c::TimeseriesCanvas, ps::PlotState, session)
    k = plot_index(ps)
    button = DOM.button(
        ui_map(_ -> has_link(ps, SelectionAsSeries) ? "Series of the selection: shown" : "Series of the selection: hidden", ps, ps.links);
        class = "si-chip", dataSiRole = "plot-link-series-$k", ariaPressed = ui_map(_ -> string(has_link(ps, SelectionAsSeries)), ps, ps.links),
    )
    toggle = Observable(0)
    track!(ps, on(_ -> set_link!(ps, SelectionAsSeries(), !has_link(ps, SelectionAsSeries)), toggle))
    # the header cuts a long legend off
    return Any[_series_control(c, ps; single = false), plot_legend(ps; role = "legend-$k"), DOM.div(button; onclick = js"() => { $(toggle).notify(1); }")]
end
canvas_controls(c::EnsembleSeriesCanvas, ps::PlotState, session) = Any[_series_control(c, ps; single = true)]

# --- settings of ensemble plots ---------------------------------------------------------------

# A dropdown for one option of an ensemble plot. A rejected value puts the old one back.
function _option_control(ps::PlotState, name::AbstractString, role::AbstractString, opts, current, apply!)
    find() = something(findfirst(o -> isequal(o[1], current()), opts), 1)
    dd = dropdown(String[o[2] for o in opts], "$role-$(plot_index(ps))"; name = "$name of plot $(plot_index(ps))", index = find())
    track!(
        ps, on(dd.option_index) do i
            (1 <= i <= length(opts)) && !isequal(opts[i][1], current()) || return nothing
            run_ui_task!(ps.session; on_error = e -> (ps.message[] = short_error(e))) do
                try
                    apply!(opts[i][1])
                finally
                    j = find()
                    dd.option_index[] == j || (dd.option_index[] = j)
                end
            end
            nothing
        end
    )
    # changed elsewhere, such as a metric that was reset with its expression
    track!(ps, on(_ -> (j = find(); dd.option_index[] == j || (dd.option_index[] = j); nothing), ps.session.view_version))
    return row(label(name), grow(dd); nowrap = true)
end

function _metric_controls(c::AbstractMetricCanvas, ps::PlotState)
    a = ps.session.adapter::EnsembleAdapter
    opts = Any[(d, d.label) for d in metric_candidates(a)]
    push!(opts, (:expr, "expression (Expression box)"), (:retcode_ok, "retcode ok (1/0)"))
    c.metric.value isa CompiledExpr && push!(opts, (c.metric.value, c.metric.value.source))
    out = Any[_option_control(ps, "Metric", "plot-metric", opts, () -> c.metric.value, v -> set_plot_option!(ps; metric = v isa SymbolDescriptor ? v.name : v))]
    a.summary || push!(out, _option_control(ps, "Reduce", "plot-reduce", REDUCE_OPTIONS, () -> c.metric.reduce, v -> set_plot_option!(ps; reduce = v)))
    return out
end

function canvas_controls(c::ParameterMapCanvas, ps::PlotState, session)
    opts = map_axis_options(ps.session.adapter)
    return Any[
        _option_control(ps, "X", "plot-x", opts, () -> c.x, v -> set_plot_option!(ps; x = v)),
        _option_control(ps, "Y", "plot-y", opts, () -> c.y, v -> set_plot_option!(ps; y = v)),
        _metric_controls(c, ps)...,
    ]
end
canvas_controls(c::DistributionCanvas, ps::PlotState, session) = _metric_controls(c, ps)

function canvas_controls(c::CompareCanvas, ps::PlotState, session)
    pins = [(item_id(it), "pinned $(item_label(it))") for it in ps.session.items if it isa PinnedItem]
    return Any[
        _option_control(ps, "Compare with", "plot-with", [(:previous, "previous selection"); pins], () -> c.with, v -> set_plot_option!(ps; with = v)),
        _metric_controls(c, ps)...,
        message(c.headline; kind = "ok", role = "plot-headline-$(plot_index(ps))"),
    ]
end
