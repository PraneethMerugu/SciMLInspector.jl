# Parameter sliders and values.

# The parameters of the active run, and where other saved runs differ.
function _saved_parameters(st::SessionState, params)
    value(a, d) = evaluate_symbol(a, d, 1)
    others = [it for it in st.items if it isa SolutionItem && item_id(it) !== st.active_item[]]
    return try
        _grouped_lines(params) do d
            v, tip = value(st.adapter, d), symbol_tooltip(d)
            diff = ["$(item_label(it)): $(_fmt(x))" for it in others for x in (value(run_adapter(it), d),) if x != v]
            "$(d.label) = $(_fmt(v))" * (isempty(diff) ? "" : "  ($(join(diff, ", ")))") * (isempty(tip) ? "" : "  · $tip")
        end
    catch e
        e isa InterruptException && rethrow()
        join([d.label for d in params], ", ")
    end
end

function parameter_section(
        session, st::SessionState, ctrl::Union{Nothing, LiveController};
        binds = ParamBinding[], set_bind = nothing,
    )
    a = st.adapter
    ctrl === nothing && !(a isa EnsembleAdapter) && return saved_parameters_section(session, st)
    params = _listed_parameters(a)
    isempty(params) && return nothing
    if a isa EnsembleAdapter
        lines = String[]
        for ax in a.axes
            lo, hi = extrema(ax.values)
            push!(lines, "$(ax.label): $(length(unique(ax.values))) values in [$(_fmt(lo)), $(_fmt(hi))] (swept)")
        end
        swept = Set(ax.name for ax in a.axes)
        for d in params
            d.name in swept && continue
            v = evaluate_symbol(a, d, 1)
            v1 = isempty(v) ? NaN : v[1]
            push!(lines, "$(d.label) = $(_fmt(v1))")
        end
        return section("Parameters", DOM.pre(join(lines, "\n"); class = "si-pre", dataSiRole = "params"))
    end
    nodes = Any[]
    last_group = ""
    for d in params
        d.tunable || continue
        g = parameter_group(d.name)
        if g != last_group
            push!(nodes, DOM.div(g; class = "si-label si-group", dataSiGroup = g))
            last_group = g
        end
        v0 = Float64(current_parameter(ctrl, d))
        bi = findfirst(b -> b.param === d.name, binds)
        bnd = bi === nothing ? nothing : binds[bi]
        # a bound slider offers exactly the notebook control's values
        fixed_stops = bnd !== nothing && bnd.domain !== nothing && length(bnd.domain) <= MAX_SLIDER_STOPS
        vals0 = fixed_stops ? Float64.(bnd.domain) : _param_range(v0)
        said = Observable(_fmt(v0))
        sl = slider(vals0, "param-$(d.name)"; name = "$(d.label) slider", value = vals0[argmin(abs.(vals0 .- v0))], ariaValuetext = said)
        ni = numberinput(v0, "param-input-$(d.name)"; name = d.label)
        track!(st, on(v -> (said[] = _fmt(v); nothing), ni.value))
        rst = btn("↺", "param-reset-$(d.name)"; compact = true, title = "Reset $(d.label) to $(_fmt(v0))")
        syncing = Ref(false)
        perr = Observable("")
        bnote = Observable(bnd === nothing ? "" : bind_note(bnd, v0))
        apply(v) = try
            set_parameter!(ctrl, d, v)     # host write-back happens in attach_bindings!
            perr[] = ""
        catch e
            e isa InterruptException && rethrow()
            perr[] = short_error(e)
        end
        # show a value in both widgets without re-applying it
        show_value! = fv -> begin
            syncing[] = true
            try
                vr = fixed_stops ? sl.values[] : _fit_range(sl.values[], fv)
                vr === sl.values[] || (sl.values[] = vr)
                sl.index[] = argmin(abs.(vr .- fv))
                ni.value[] = fv
            finally
                syncing[] = false
            end
            nothing
        end
        # the active item's value changed elsewhere (rewind, fork, other item steered, host control)
        track!(
            st, on(ctrl.param_version) do _
                fv = Float64(current_parameter(ctrl, d))
                fv == ni.value[] || show_value!(fv)
                bnd === nothing || (bnote[] = bind_note(bnd, fv))
                nothing
            end
        )
        if bnd !== nothing
            # host control moved: follow it in the widgets (the controller already applied it)
            track!(
                st, on(bnd.obs) do v
                    (v isa Real && isfinite(v)) || return nothing
                    show_value!(Float64(v))
                end
            )
        end
        track!(
            st, on(sl.value) do v
                syncing[] && return nothing
                syncing[] = true
                try
                    ni.value[] = Float64(v)
                finally
                    syncing[] = false
                end
                apply(Float64(v))
                nothing
            end
        )
        track!(
            st, on(ni.value) do v
                syncing[] && return nothing
                if !(v isa Real && isfinite(v))
                    perr[] = "$(d.label): enter a finite number"
                    return nothing
                end
                fv = Float64(v)
                show_value!(fv)
                apply(fv)
                nothing
            end
        )
        track!(
            st, on(rst.value) do _
                show_value!(v0)
                apply(v0)
                nothing
            end
        )
        push!(
            nodes, DOM.div(
                row(
                    label(d.label; title = symbol_tooltip(d)),
                    (bnd === nothing ? () : (DOM.span("⇄ $(bnd.control)"; class = "si-label si-bound", title = "bound to the control $(bnd.control)"),))...,
                    DOM.div(ni; class = "si-grow"), rst; nowrap = true,
                ),
                sl, message(perr; kind = "error"),
                (bnd === nothing ? () : (message(bnote; role = "param-bind-note-$(d.name)"),))...;
                class = "si-param", dataSiParam = String(d.name),
                dataSiBound = bnd === nothing ? "" : String(bnd.control)
            )
        )
    end
    fixed = filter(d -> !d.tunable, params)
    if !isempty(fixed)
        txt = _grouped_lines(fixed) do d
            "$(d.label) = $(_fmt(Float64(current_parameter(ctrl, d))))"
        end
        push!(nodes, DOM.div("Fixed (not tunable)"; class = "si-label si-group"))
        push!(nodes, DOM.pre(txt; class = "si-pre", dataSiRole = "params-fixed"))
    end
    isempty(nodes) && return nothing
    note(s) = s === :finished ? "This run has finished: press Restart to run it with new values" : "A change acts from now on"
    acts = Observable(note(ctrl.status[]))
    track!(st, on(s -> (acts[] == note(s) || (acts[] = note(s)); nothing), ctrl.status))
    return section("Parameters", DOM.div(acts; class = "si-label si-wrap", dataSiRole = "params-note"), nodes...; role = "parameters")
end

const MAX_STRIDE = 10_000   # integrator steps per Step click / frame
const MAX_SLIDER_STOPS = 2_001  # longest notebook-control domain mirrored as slider stops

# Default slider range for a value: [0, 2.5|v|] (or symmetric for negatives) in round steps, about 200 of them.
function _param_range(v::Real)
    hi = v == 0 ? 1.0 : 2.5 * abs(v)
    return _round_stops(v < 0 ? -hi : 0.0, hi, v)
end

# Multiples of a round step (1, 2 or 5 of some power of ten) that cover `lo` to `hi`, and the value `v` itself.
function _round_stops(lo::Real, hi::Real, v::Real)
    least = (hi - lo) / 200
    ten = exp10(floor(log10(least)))
    step = ten * (least <= ten * (1 + 1.0e-9) ? 1 : least <= 2ten * (1 + 1.0e-9) ? 2 : least <= 5ten * (1 + 1.0e-9) ? 5 : 10)
    stops = [round(k * step; sigdigits = 12) for k in floor(Int, lo / step + 1.0e-6):ceil(Int, hi / step - 1.0e-6)]
    return lo <= v <= hi && !(v in stops) ? sort!(push!(stops, v)) : stops
end

function _fit_range(vr::AbstractVector, v::Real)
    natural = _param_range(v)
    room = 0.25 * abs(v)
    lo, hi = v < vr[1] ? v - room : vr[1], v > vr[end] ? v + room : vr[end]
    hi - lo > 50 * (natural[end] - natural[1]) && return natural
    return lo == vr[1] && hi == vr[end] ? vr : _round_stops(lo, hi, v)
end

# Lines for parameters, with a `[group]` header whenever the structural group changes.
function _grouped_lines(f, params)
    lines = String[]
    last = ""
    for d in params
        g = parameter_group(d.name)
        if g != last
            push!(lines, "[$g]")
            last = g
        end
        push!(lines, f(d))
    end
    return join(lines, "\n")
end
