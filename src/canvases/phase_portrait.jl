# 2D/3D state-space phase portrait with color encodings, the other visible items, and (for exactly two
# states of an ODE/SDE) the drift vector field and nullclines.

"""
    PhasePortraitCanvas(spec::PhaseSpec)

State-space trajectory in 2D (`Axis`) or 3D (`Axis3`). The axes are the `idxs` of the spec; by
default the first three states give a 3D view and two states a 2D view.
Encodings color the trajectory automatically (by time, or in the color of the run when several are
shown), by time, speed ‖Δu/Δt‖ (computed), direction of the first
axis (categorical, computed), or the active SafeExpr (computed). For systems with exactly two
states (ODE or SDE drift) the 2D view also draws the vector field and the `ẋ = 0` / `ẏ = 0`
nullclines. Clicking a 2D view selects the nearest state of any visible item.
"""
mutable struct PhasePortraitCanvas <: AbstractDomainCanvas
    const spec::PhaseSpec
    projection::Vector{SymbolDescriptor}
    gl::Any
    ax::Any
    colorbar::Any
    plot::Any                                              # the `phaseportrait!` of the current axis
    box::Observable{RenderFrameBox{PhaseCurve}}
    marks::PhaseMarks
    vf_box::Observable{RenderFrameBox{VectorField}}
    cb_limits::Observable{Any}
    cb_colormap::Observable{Any}
    cb_ticks::Observable{Any}
    cb_label::Observable{Any}
    projection_options::Vector{Vector{SymbolDescriptor}}
end

function PhasePortraitCanvas(spec::PhaseSpec = PhaseSpec())
    none = Makie.Point2f[]
    return PhasePortraitCanvas(
        spec, SymbolDescriptor[], nothing, nothing, nothing, nothing,
        Observable(RenderFrameBox{PhaseCurve}(PhaseCurve(none, Float32[], (0.0f0, 1.0f0), none, Makie.RGBAf[]), 0)),
        PhaseMarks(none, Makie.RGBAf[], none), Observable(RenderFrameBox(NO_FIELD, 0)),
        Observable{Any}((0.0f0, 1.0f0)), Observable{Any}(:viridis), Observable{Any}(Makie.automatic),
        Observable{Any}("time"), Vector{SymbolDescriptor}[],
    )
end

make_canvas(spec::PhaseSpec, ::AbstractRunAdapter) = PhasePortraitCanvas(spec)
canvas_spec(c::PhasePortraitCanvas, ps::PlotState) =
    PhaseSpec(; idxs = Tuple(_idx_of.(c.projection)), encoding = ps.encoding[].id, vector_field = c.spec.vector_field)
accepts_selection(::PhasePortraitCanvas, sel) = sel isa StatePoint
pick_hint(c::PhasePortraitCanvas) = length(c.projection) == 3 ? PICK_HINT_3D : PICK_HINT
accepts_overlays(::PhasePortraitCanvas) = true
canvas_axes(c::PhasePortraitCanvas) = Any[x for x in (c.ax, c.colorbar) if x !== nothing]

_phase_candidates(a::AbstractRunAdapter) = filter(d -> d.kind in (:state, :observed), inspectable_symbols(a))

function _projection_options(a::AbstractRunAdapter)
    cand = _phase_candidates(a)
    cand = cand[1:min(end, 6)]
    opts = Vector{SymbolDescriptor}[]
    nc = length(cand)
    if nc >= 3
        push!(opts, cand[1:3])
        for (i, j, k) in ((1, 2, 4), (1, 3, 4), (2, 3, 4))
            k <= nc && push!(opts, cand[[i, j, k]])
        end
    end
    for i in 1:nc, j in (i + 1):nc
        push!(opts, cand[[i, j]])
    end
    return opts
end

# What `:auto` stands for: the color of the run as soon as there are others to tell it from, else time.
_shown_encoding(ps::PlotState, enc::EncodingSpec) = enc.id !== :auto ? enc :
    isempty(compared_items(ps)) ? EncodingSpec(:time, "Color: time") : EncodingSpec(:run, "Color: run")

projection_label(p::Vector{SymbolDescriptor}) = join([d.label for d in p], " – ") * (length(p) == 3 ? " (3D)" : "")

function available_encodings(::PhasePortraitCanvas, a::AbstractRunAdapter)
    return EncodingSpec[
        EncodingSpec(:auto, "Color: automatic"),
        EncodingSpec(:time, "Color: time"),
        EncodingSpec(:speed, "Color: speed ‖Δu/Δt‖"; computed = true),
        EncodingSpec(:direction, "Color: direction of 1st axis"; categorical = true, computed = true),
        EncodingSpec(:expr, "Color: expression"; computed = true),
    ]
end

# --- channel data (invariant 3: populated before activation, read-only afterwards) ----------

function populate_channel!(c::PhasePortraitCanvas, ps::PlotState, enc::EncodingSpec)
    if enc.id === :speed
        ps.channels[:speed] = speed_values(ps.session.adapter)
    elseif enc.id === :direction
        ps.channels[:direction] = direction_values(ps.session.adapter, first(c.projection))
    elseif enc.id === :expr
        ys = expr_series(ps.session)
        ys === nothing && throw(SafeExprError("Set a scalar expression first (Expression → Eval)"))
        ps.channels[:expr] = ys
    end
    return nothing
end

function _channel_stale(ps::PlotState, enc::EncodingSpec)
    enc.computed || return false
    ch = get(ps.channels, enc.id, nothing)
    return ch === nothing || length(ch) != frame_count(ps.session.adapter)
end

# --- frame computation -------------------------------------------------------------------

function compute_phase_frame(c::PhasePortraitCanvas, ps::PlotState)
    enc = _shown_encoding(ps, ps.encoding[])
    values = enc.computed ? ps.channels[enc.id]::Vector{Float64} : nothing   # KeyError here means invariant 3 was violated
    others = [run_adapter(it) => run_color(ps, it) for it in overlay_items(ps)]
    return phase_curve(ps.session.adapter, c.projection; values, enc.categorical, others)
end

# Each visible item at its own frame for the cursor, the active one last; items that do not cover it have no
# marker. And the selected state.
function compute_phase_marks(c::PhasePortraitCanvas, ps::PlotState)
    at = Tuple{Any, Int, Makie.RGBAf}[]
    for it in [overlay_items(ps); active_item(ps.session)]
        i = item_frame(ps, it)
        i === nothing || push!(at, (run_adapter(it), i, run_color(ps, it)))
    end
    return phase_marks(c.projection, at, _selected_frame(ps))
end

function _selected_frame(ps::PlotState)
    sel = ps.selection[]
    (sel isa StatePoint && is_visible(ps, sel.item)) || return nothing
    a = run_adapter(find_item(ps.session, sel.item))
    i = frame_at(a, cursor_for(a, sel.t))
    return i === nothing ? nothing : (a, i)
end

# With the parameters and the time of the state that is shown, over all runs that are.
function compute_vector_field(c::PhasePortraitCanvas, ps::PlotState; box = nothing)
    c.spec.vector_field && length(c.projection) == 2 || return NO_FIELD
    a = ps.session.adapter
    is_field(a) && return NO_FIELD
    box === nothing && (box = field_box([run_adapter(it) for it in [active_item(ps.session); overlay_items(ps)]], c.projection))
    return arrow_field(a, c.projection, current_frame(ps), current_time(ps); box)
end

# --- mounting ------------------------------------------------------------------------------

function _resolve_projection(c::PhasePortraitCanvas, a::AbstractRunAdapter)
    c.projection_options = _projection_options(a)
    isempty(c.projection_options) && throw(ArgumentError("PhasePortraitCanvas needs at least two scalar states"))
    if c.spec.idxs !== nothing
        sel = SymbolDescriptor[resolve_idx(a, i) for i in c.spec.idxs]
        any(o -> o == sel, c.projection_options) || pushfirst!(c.projection_options, sel)
        return sel
    end
    return _default_projection(a)
end

# The first three states, or two when there are no more.
function _default_projection(a::AbstractRunAdapter)
    opts = _projection_options(a)
    return count(d -> d.kind === :state, inspectable_symbols(a)) >= 3 ? opts[1] : first(filter(o -> length(o) == 2, opts))
end

function _build_axis!(c::PhasePortraitCanvas, ps::PlotState)
    c.ax === nothing || delete!(c.ax)
    labels, three = [d.label for d in c.projection], length(c.projection) == 3
    ax = c.ax = three ? Makie.Axis3(c.gl[1, 1]; xlabel = labels[1], ylabel = labels[2], zlabel = labels[3], title = "Phase portrait (3D)") :
        Makie.Axis(c.gl[1, 1]; xlabel = labels[1], ylabel = labels[2], title = "Phase portrait")
    style_axis!(ax, ps.session.theme[])      # first: compiling the plot takes a moment, and the page shows the axis meanwhile
    curve, field = c.box[].data, c.vf_box[].data
    c.plot = phaseportrait!(ax, curve, c.marks, field; colormap = c.cb_colormap[], markersize = three ? 14 : 13, _phase_colors(ps.session.theme[])...)
    if !three
        ax.subtitle[] = _nullcline_note(c, field)
        wire_axis_clicks!(pos -> handle_click!(ps, pos), ax, ps)
    end
    return ax
end

_phase_colors(t::InspectorTheme) = (;
    markerstrokecolor = makie_color(t.plot_fg), selectedcolor = pick_color(t), arrowcolor = (makie_color(t.muted), 0.7),
    nullclinecolors = (series_color(t, 1), series_color(t, 2)),
)

function _push_phase!(c::PhasePortraitCanvas; attrs...)
    c.ax === nothing && return nothing
    field = c.vf_box[].data
    push_plot!(c.plot, c.box[].data, c.marks, field; colormap = c.cb_colormap[], attrs...)
    c.ax isa Makie.Axis && (c.ax.subtitle[] = _nullcline_note(c, field))
    return nothing
end

# the dashed curves need a key: they are the zero sets of the two projected derivatives
_nullcline_note(c::PhasePortraitCanvas, f::VectorField) =
    f.valid ? "dashed: nullclines d$(c.projection[1].label)/dt = 0 and d$(c.projection[2].label)/dt = 0" : f.note

function _update_colorbar!(c::PhasePortraitCanvas, ps::PlotState, chosen::EncodingSpec, f::PhaseCurve)
    t, enc = ps.session.theme[], _shown_encoding(ps, chosen)
    if enc.id === :run
        # one color for the whole curve, so there is nothing for a color bar to say
        color = run_color(ps, active_item(ps.session))
        c.cb_colormap[] = [color, color]
        _show_colorbar!(c, ps, false)
        return nothing
    end
    # invariant 4: limits/colormap/ticks are Observable{Any} and swap between numeric and
    # categorical forms
    if enc.categorical
        d = first(c.projection)
        lims, cmap, ticks = categorical_colorbar(["$(d.label) ↓", "$(d.label) ↑"], [series_color(t, 6), series_color(t, 3)])
        c.cb_colormap[] = cmap
        c.cb_limits[] = lims
        c.cb_ticks[] = ticks
    else
        c.cb_colormap[] = :viridis
        c.cb_limits[] = f.colorrange
        c.cb_ticks[] = Makie.automatic
    end
    _show_colorbar!(c, ps, true)
    c.cb_label[] = enc.id === :time ? time_label(ps.session.adapter) : enc.id === :expr && ps.session.compiled_expr !== nothing ? ps.session.compiled_expr.source : enc.label
    return nothing
end

# The color bar is made once and hidden when it says nothing. Making or deleting a block waits for the browser, and
# without end when nobody has the page open.
function _show_colorbar!(c::PhasePortraitCanvas, ps::PlotState, show::Bool)
    if c.colorbar === nothing
        c.colorbar = Makie.Colorbar(c.gl[1, 2]; colormap = c.cb_colormap, limits = c.cb_limits, ticks = c.cb_ticks, label = c.cb_label, width = 12)
        style_axis!(c.colorbar, ps.session.theme[])
    end
    has_colorbar(c) === show && return nothing
    c.colorbar.blockscene.visible[] = show
    for part in (:ticksvisible, :ticklabelsvisible, :labelvisible)      # hidden ones take no room
        getproperty(c.colorbar, part)[] = show
    end
    c.colorbar.width[] = show ? 12 : 0
    Makie.colgap!(c.gl, 1, show ? Makie.Fixed(18) : Makie.Fixed(0))
    return nothing
end
has_colorbar(c::PhasePortraitCanvas) = c.colorbar !== nothing && c.colorbar.blockscene.visible[]

# Compute everything anew without drawing yet; the listeners of the two boxes draw.
function _recompute!(c::PhasePortraitCanvas, ps::PlotState; field::Bool = true)
    enc = ps.encoding[]
    _channel_stale(ps, enc) && populate_channel!(c, ps, enc)
    f = compute_phase_frame(c, ps)
    c.marks = compute_phase_marks(c, ps)
    field && (c.vf_box.val = RenderFrameBox(compute_vector_field(c, ps), c.vf_box[].version + 1))
    c.box.val = RenderFrameBox{PhaseCurve}(f, c.box[].version + 1)
    _update_colorbar!(c, ps, enc, f)
    return nothing
end

function refresh!(c::PhasePortraitCanvas, ps::PlotState; field::Bool = true)
    c.ax === nothing && return nothing
    _recompute!(c, ps; field)
    notify(c.box)
    c.ax isa Makie.Axis && Makie.reset_limits!(c.ax)
    return nothing
end

function _marks_only!(c::PhasePortraitCanvas, ps::PlotState)
    c.ax === nothing && return nothing
    c.marks = compute_phase_marks(c, ps)
    Makie.update!(c.plot; arg2 = c.marks)
    return nothing
end

# The clock moved: the markers do, and the vector field where parameters were changed on the way or it depends on time.
function _clock_moved!(c::PhasePortraitCanvas, ps::PlotState)
    c.ax === nothing && return nothing
    old = c.vf_box[].data
    old.valid || return _marks_only!(c, ps)
    f = compute_vector_field(c, ps; box = ((old.gx[1], old.gx[end]), (old.gy[1], old.gy[end])))
    isequal(f.f1, old.f1) && isequal(f.f2, old.f2) && return _marks_only!(c, ps)
    c.vf_box.val = RenderFrameBox(f, c.vf_box[].version + 1)
    c.marks = compute_phase_marks(c, ps)
    Makie.update!(c.plot; arg2 = c.marks, arg3 = f)
    return nothing
end

function set_projection!(c::PhasePortraitCanvas, ps::PlotState, proj::Vector{SymbolDescriptor})
    same_axis = length(c.projection) == length(proj) && c.ax !== nothing
    c.projection = proj
    # direction channel depends on the projection: repopulate before re-render
    ps.encoding[].computed && populate_channel!(c, ps, ps.encoding[])
    _recompute!(c, ps)
    if same_axis
        for (name, d) in zip((:xlabel, :ylabel, :zlabel), proj)
            getproperty(c.ax, name)[] = d.label
        end
        notify(c.box)
    else
        _build_axis!(c, ps)
    end
    c.ax isa Makie.Axis && Makie.reset_limits!(c.ax)
    view_changed!(ps)
    return c
end

function mount_canvas!(c::PhasePortraitCanvas, slot, ps::PlotState)
    c.projection = _resolve_projection(c, ps.session.adapter)
    c.gl = Makie.GridLayout(slot)
    enc = ps.encoding.val = find_encoding(ps, c.spec.encoding)
    enc.computed && populate_channel!(c, ps, enc)
    _recompute!(c, ps)
    _build_axis!(c, ps)
    track!(ps, on(_ -> _push_phase!(c), c.box))
    track!(ps, on(_ -> refresh!(c, ps), ps.session.data_version))
    track!(ps, on(_ -> _clock_moved!(c, ps), ps.cursor))
    track!(ps, on(_ -> _marks_only!(c, ps), ps.selection))
    track!(ps, on(enc -> apply_encoding!(c, ps, enc), ps.encoding))
    track!(
        ps, on(ps.session.expr_version) do _
            ps.encoding[].id === :expr || return nothing
            if ps.session.compiled_expr === nothing
                # expression cleared while displayed: fall back to the default encoding
                set_encoding!(ps, first(available_encodings(c, ps.session.adapter)))
            else
                ys = expr_series(ps.session)
                ys === nothing || (ps.channels[:expr] = ys; refresh!(c, ps; field = false))
            end
            nothing
        end
    )
    track!(
        ps, on(ps.session.theme) do th
            apply_theme_to_axes!(c, th)
            _recompute!(c, ps; field = false)       # the colors of the runs are of the theme
            _push_phase!(c; _phase_colors(th)...)
            nothing
        end
    )
    return c
end

function apply_encoding!(c::PhasePortraitCanvas, ps::PlotState, enc::EncodingSpec)
    refresh!(c, ps; field = false)
    return nothing
end

const PICK_RADIUS = 40.0   # pixels: a click farther than this from every state selects nothing

function pick_at(c::PhasePortraitCanvas, ps::PlotState, pos)
    length(c.projection) == 2 || return NoSelection()
    lims = c.ax isa Makie.Axis ? c.ax.finallimits[] : nothing
    wx, wy = lims === nothing ? (1.0, 1.0) : (Float64(lims.widths[1]), Float64(lims.widths[2]))
    px, py = c.ax isa Makie.Axis ? Float64.(Tuple(c.ax.scene.viewport[].widths)) : (1.0, 1.0)
    best, sel = PICK_RADIUS, NoSelection()
    for it in [active_item(ps.session); overlay_items(ps)]
        a = run_adapter(it)
        xs, ys = symbol_series(a, c.projection[1]), symbol_series(a, c.projection[2])
        for i in eachindex(xs)
            d = hypot((xs[i] - pos[1]) / wx * px, (ys[i] - pos[2]) / wy * py)
            isfinite(d) && d < best || continue
            best, sel = d, StatePoint(item_id(it), run_times(a)[i])
        end
    end
    return sel
end
