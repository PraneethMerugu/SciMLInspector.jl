# Heatmap canvas for array-valued states: 1-D kymograph (x vs t), 2-D image, 3-D slice.

"""
    FieldSliceCanvas(spec::Union{FieldSliceSpec, KymographSpec})

Heatmap of an array-valued state. 1-D states (long unnamed vectors) are drawn as a
kymograph (time on x, index on y; of more than $(KYMOGRAPH_COLUMNS) frames an even selection, which the title says) with a time cursor; 2-D states as an image of the current
frame; 3-D states as an orthogonal slice with axis/index selectors. Encodings: value,
Δ from t₀, gradient magnitude |∇u| (within the slice), sign (categorical), and the active SafeExpr evaluated
elementwise (`u` is the field). The color range is that of the current frame (`:frame`), the first
frame (`:fixed_t0`), or the whole run (`:global`, sampled in live runs and where every frame would take too long).
"""
mutable struct FieldSliceCanvas <: AbstractDomainCanvas
    const spec::Union{FieldSliceSpec, KymographSpec}
    range_mode::Symbol          # as in the spec; `_range_mode` says what `:auto` means for the run
    diverging::Bool
    global_range::Any            # (key, range, all frames?) of the last `:global` range, so moving the clock does not scan the run
    mode::Symbol
    dims::Tuple
    slice_axis::Int
    slice_index::Int
    gl::Any
    ax::Any
    colorbar::Any
    plot::Any                    # the `fieldslice!`
    box::Observable{RenderFrameBox{FieldFrame}}
    cb_limits::Observable{Any}
    cb_colormap::Observable{Any}
    cb_ticks::Observable{Any}
    cb_label::Observable{Any}
end

# A live run has no whole run yet: its range would move with every step.
_range_mode(c, a::AbstractRunAdapter) = c.range_mode !== :auto ? c.range_mode : a isa IntegratorAdapter ? :frame : :global

function FieldSliceCanvas(spec::Union{FieldSliceSpec, KymographSpec})
    f0 = FieldFrame(Float32[1, 2], Float32[1, 2], zeros(Float32, 2, 2), (0.0f0, 1.0f0), false, "", "", "")
    return FieldSliceCanvas(
        spec, spec isa FieldSliceSpec ? spec.range : :auto, spec.diverging, nothing, :image, (), 3, 1, nothing, nothing, nothing, nothing,
        Observable(RenderFrameBox(f0, 0)),
        Observable{Any}((0.0f0, 1.0f0)), Observable{Any}(:viridis), Observable{Any}(Makie.automatic), Observable{Any}("u"),
    )
end

make_canvas(spec::Union{FieldSliceSpec, KymographSpec}, ::AbstractRunAdapter) = FieldSliceCanvas(spec)
function canvas_spec(c::FieldSliceCanvas, ps::PlotState)
    enc = ps.encoding[].id
    c.mode === :kymograph && return KymographSpec(; encoding = enc, c.diverging)
    c.mode === :slice || return FieldSliceSpec(; encoding = enc, range = c.range_mode, c.diverging)
    return FieldSliceSpec(; encoding = enc, range = c.range_mode, axis = c.slice_axis, index = c.slice_index, c.diverging)
end
accepts_selection(::FieldSliceCanvas, sel) = sel isa SiteSelection
canvas_axes(c::FieldSliceCanvas) = Any[x for x in (c.ax, c.colorbar) if x !== nothing]

function available_encodings(::FieldSliceCanvas, ::AbstractRunAdapter)
    return EncodingSpec[
        EncodingSpec(:value, "Value u"),
        EncodingSpec(:delta_t0, "Δ from t₀ (u − u₀)"; computed = true),
        EncodingSpec(:gradient, "Gradient |∇u|"; computed = true),
        EncodingSpec(:sign, "Sign of u"; categorical = true, computed = true),
        EncodingSpec(:expr, "Expression (elementwise)"; computed = true),
    ]
end

_channel(c::FieldSliceCanvas, ps::PlotState, id::Symbol, i::Integer) = field_values(ps.session.adapter, id, i; expr = ps.session.compiled_expr, axis = c.slice_axis)

function populate_channel!(c::FieldSliceCanvas, ps::PlotState, enc::EncodingSpec)
    cache = Dict{Int, Array{Float64}}()
    frames = c.mode === :kymograph ? plot_indices(frame_count(ps.session.adapter); maxn = KYMOGRAPH_COLUMNS) : [current_frame(ps), 1]
    for i in unique(frames)
        cache[i] = _channel(c, ps, enc.id, i)
    end
    ps.channels[enc.id] = cache
    return nothing
end

function _channel_array(c::FieldSliceCanvas, ps::PlotState, enc::EncodingSpec, i::Integer)
    enc.computed || return state_at(ps.session.adapter, i)
    cache = ps.channels[enc.id]::Dict{Int, Array{Float64}}   # KeyError => invariant 3 violated
    return get!(() -> _channel(c, ps, enc.id, i), cache, i)
end

_frame_matrix(c::FieldSliceCanvas, ps::PlotState, enc::EncodingSpec, i::Integer) = _slice_matrix(_channel_array(c, ps, enc, i), c.slice_axis, c.slice_index)

function compute_field_frame(c::FieldSliceCanvas, ps::PlotState)
    enc, a = ps.encoding[], ps.session.adapter
    c.mode === :kymograph && return kymograph_frame(a, enc.id, i -> _channel_array(c, ps, enc, i); c.diverging)
    vals, how = _frame_matrix(c, ps, enc, current_frame(ps)), _range_mode(c, a)
    range = enc.categorical ? SIGN_RANGE : how === :global ? _global_range(c, ps, enc, vals) : _finite_extrema(how === :fixed_t0 ? _frame_matrix(c, ps, enc, 1) : vals)
    # outside the run the nearest frame is drawn, and the title says so
    return image_frame(vals, enc.id, range, _slice_axes(length(c.dims), c.slice_axis); c.diverging, note = outside_note(ps))
end

# Range over the run. The frame that is shown, `vals`, always fits into it. A live run changes too often to look at
# all of it.
function _global_range(c::FieldSliceCanvas, ps::PlotState, enc::EncodingSpec, vals)
    st = ps.session
    key = (st.active_item[], st.data_version[], st.expr_version[], enc.id, c.slice_axis, c.slice_index)
    if c.global_range === nothing || c.global_range[1] != key
        live = st.adapter isa IntegratorAdapter
        values_at(i) = field_slice(_channel(c, ps, enc.id, i), c.slice_axis, c.slice_index)
        maxn = !live ? typemax(Int) : enc.computed ? 40 : 200
        seconds = c.mode === :slice ? RANGE_SECONDS / 4 : RANGE_SECONDS      # every slice has its range, and a slider moves through them
        r, whole = field_range(values_at, frame_count(st.adapter); shown = current_frame(ps), maxn, seconds)
        c.global_range = (key, r, whole)
    end
    _, (lo, hi), whole = c.global_range
    whole && return lo, hi
    new = _extended((lo, hi), vals)
    new == (lo, hi) || (c.global_range = (key, new, false))
    return new
end

_field_title(c::FieldSliceCanvas) = c.mode === :kymograph ? "Field kymograph" : c.mode === :slice ? "Field slice" : "Field"

_full_title(c::FieldSliceCanvas, f::FieldFrame) = isempty(f.note) ? _field_title(c) : _field_title(c) * " · " * f.note

# Where the selected site is drawn, or NaN when it is not in this view.
function _site_mark(c::FieldSliceCanvas, ps::PlotState)
    none = [Makie.Point2f(NaN32, NaN32)]
    sel = ps.selection[]
    (sel isa SiteSelection && sel.item === ps.session.active_item[] && length(sel.site) == length(c.dims)) || return none
    c.mode === :kymograph && return [Makie.Point2f(_cursor_x(ps), sel.site[1])]
    if c.mode === :slice
        sel.site[c.slice_axis] == c.slice_index || return none
        i, j = (sel.site[d] for d in 1:3 if d != c.slice_axis)
        return [Makie.Point2f(i, j)]
    end
    return [Makie.Point2f(sel.site[1], sel.site[2])]
end
# The clock, where time is an axis.
_time_mark(c::FieldSliceCanvas, ps::PlotState) = c.mode === :kymograph ? [_cursor_x(ps)] : Float32[]
_push_site!(c::FieldSliceCanvas, ps::PlotState) = (c.ax === nothing || Makie.update!(c.plot; arg2 = _site_mark(c, ps)); nothing)

function _push_field!(c::FieldSliceCanvas, ps::PlotState, f::FieldFrame)
    c.ax === nothing && return nothing
    c.ax.title[] = _full_title(c, f)
    push_plot!(c.plot, f, _site_mark(c, ps), _time_mark(c, ps); colormap = c.cb_colormap[])
    c.ax.xlabel[] = f.xlabel
    c.ax.ylabel[] = f.ylabel
    return nothing
end

# The gradient of a slice names the axes it is taken along.
_encoding_label(c::FieldSliceCanvas, enc::EncodingSpec) =
    enc.id === :gradient && c.mode === :slice ? "$(enc.label) along $(join(_slice_axes(3, c.slice_axis), " and "))" : enc.label

function _update_field_colorbar!(c::FieldSliceCanvas, ps::PlotState, enc::EncodingSpec, f::FieldFrame)
    t = ps.session.theme[]
    if enc.categorical
        lims, cmap, ticks = categorical_colorbar(["< 0", "0", "> 0"], [series_color(t, 1), makie_color(t.muted), series_color(t, 7)])
        c.cb_colormap[] = cmap
        c.cb_limits[] = lims
        c.cb_ticks[] = ticks
    else
        c.cb_colormap[] = f.diverging ? :balance : :viridis
        c.cb_limits[] = f.colorrange
        c.cb_ticks[] = Makie.automatic
    end
    lbl = enc.id === :expr && ps.session.compiled_expr !== nothing ? ps.session.compiled_expr.source : _encoding_label(c, enc)
    lbl = eltype(state_at(ps.session.adapter, 1)) <: Complex && enc.id !== :expr ? "Re u: " * lbl : lbl
    c.cb_label[] = any(isfinite, f.values) ? lbl : lbl * " (no finite values)"
    return nothing
end

function refresh!(c::FieldSliceCanvas, ps::PlotState)
    c.ax === nothing && return nothing
    enc = ps.encoding[]
    if enc.computed && c.mode === :kymograph
        cache = get(ps.channels, enc.id, nothing)
        n = frame_count(ps.session.adapter)
        if cache === nothing || !all(i -> haskey(cache, i), plot_indices(n; maxn = KYMOGRAPH_COLUMNS))
            populate_channel!(c, ps, enc)
        end
    elseif enc.computed && !haskey(ps.channels, enc.id)
        populate_channel!(c, ps, enc)
    end
    f = compute_field_frame(c, ps)
    _update_field_colorbar!(c, ps, enc, f)
    c.box[] = RenderFrameBox(f, c.box[].version + 1)
    Makie.reset_limits!(c.ax)
    return nothing
end

function _invalidate_live_channels!(ps::PlotState)
    ps.session.adapter isa IntegratorAdapter || return nothing
    for (k, v) in ps.channels
        v isa Dict && empty!(v)
    end
    return nothing
end

_field_plot_colors(t::InspectorTheme) =
    (; nan_color = makie_color(t.danger), atcolor = makie_color(t.warn), sitecolor = pick_color(t), sitestrokecolor = makie_color(t.plot_bg))

function mount_canvas!(c::FieldSliceCanvas, slot, ps::PlotState)
    a = ps.session.adapter
    u = state_at(a, current_frame(ps))
    c.dims = size(u)
    c.mode = ndims(u) == 1 ? :kymograph : ndims(u) == 2 ? :image : :slice
    if c.mode === :slice
        c.slice_axis = c.spec.axis
        n = size(u, c.slice_axis)
        c.slice_index = c.spec.index == 0 ? cld(n, 2) : clamp(c.spec.index, 1, n)
    end
    c.gl = Makie.GridLayout(slot)
    enc = ps.encoding.val = find_encoding(ps, c.spec.encoding)
    enc.computed && populate_channel!(c, ps, enc)
    f = compute_field_frame(c, ps)
    c.box.val = RenderFrameBox(f, 1)
    _update_field_colorbar!(c, ps, enc, f)
    t = ps.session.theme[]
    ax = Makie.Axis(c.gl[1, 1]; title = _full_title(c, f), xlabel = f.xlabel, ylabel = f.ylabel, aspect = c.mode === :kymograph ? nothing : Makie.DataAspect())
    c.ax = ax
    style_axis!(ax, t)
    c.plot = fieldslice!(ax, f, _site_mark(c, ps), _time_mark(c, ps); colormap = c.cb_colormap[], _field_plot_colors(t)...)
    c.colorbar = Makie.Colorbar(c.gl[1, 2]; colormap = c.cb_colormap, limits = c.cb_limits, ticks = c.cb_ticks, label = c.cb_label, width = 12)
    style_axis!(c.colorbar, t)
    track!(ps, on(b -> _push_field!(c, ps, b.data), c.box))
    track!(
        ps, on(ps.session.data_version) do _
            _invalidate_live_channels!(ps)
            refresh!(c, ps)
        end
    )
    track!(
        ps, on(ps.cursor) do _
            if c.mode === :kymograph
                Makie.update!(c.plot; arg2 = _site_mark(c, ps), arg3 = _time_mark(c, ps))
            else
                refresh!(c, ps)
            end
            nothing
        end
    )
    track!(ps, on(_ -> _push_site!(c, ps), ps.selection))
    track!(ps, on(enc -> apply_encoding!(c, ps, enc), ps.encoding))
    track!(
        ps, on(ps.session.expr_version) do _
            ps.encoding[].id === :expr || return nothing
            if ps.session.compiled_expr === nothing
                # expression cleared while displayed: fall back to the default encoding
                set_encoding!(ps, first(available_encodings(c, ps.session.adapter)))
            else
                populate_channel!(c, ps, ps.encoding[])
                refresh!(c, ps)
            end
            nothing
        end
    )
    track!(
        ps, on(ps.session.theme) do th
            apply_theme_to_axes!(c, th)
            Makie.update!(c.plot; _field_plot_colors(th)...)
            ps.encoding[].categorical && refresh!(c, ps)
            nothing
        end
    )
    wire_axis_clicks!(pos -> handle_click!(ps, pos), ax, ps)
    return c
end

apply_encoding!(c::FieldSliceCanvas, ps::PlotState, ::EncodingSpec) = refresh!(c, ps)

function set_slice!(c::FieldSliceCanvas, ps::PlotState, axis::Integer, index::Integer)
    c.mode === :slice || return c
    axis == c.slice_axis || delete!(ps.channels, :gradient)      # taken within the slices of the axis before
    c.slice_axis = clamp(Int(axis), 1, 3)
    c.slice_index = clamp(Int(index), 1, c.dims[c.slice_axis])
    refresh!(c, ps)
    view_changed!(ps)
    return c
end

function set_range_mode!(c::FieldSliceCanvas, ps::PlotState, mode::Symbol)
    mode in RANGE_MODES || throw(ArgumentError("bad range mode $mode"))
    c.range_mode = mode
    refresh!(c, ps)
    view_changed!(ps)
    return c
end

function set_diverging!(c::FieldSliceCanvas, ps::PlotState, on_::Bool)
    c.diverging = on_
    refresh!(c, ps)
    view_changed!(ps)
    return c
end

function pick_at(c::FieldSliceCanvas, ps::PlotState, pos)
    id, f = ps.session.active_item[], c.box[].data
    c.mode === :kymograph && return SiteSelection(id, (clamp(round(Int, pos[2]), 1, size(f.values, 2)),))
    i, j = round(Int, pos[1]), round(Int, pos[2])
    (1 <= i <= size(f.values, 1) && 1 <= j <= size(f.values, 2)) || return NoSelection()
    if c.mode === :slice
        rest = [d for d in 1:3 if d != c.slice_axis]
        return SiteSelection(id, ntuple(d -> d == c.slice_axis ? c.slice_index : d == rest[1] ? i : j, 3))
    end
    return SiteSelection(id, (i, j))
end

click_time(c::FieldSliceCanvas, ps::PlotState, pos) = c.mode === :kymograph ? Float64(pos[1]) : nothing

# The displayed value of the site when the encoding shows something other than `u`.
function selection_note(c::FieldSliceCanvas, ps::PlotState, sel::SiteSelection)
    enc = ps.encoding[]
    (enc.id === :value || sel.item !== ps.session.active_item[]) && return ""
    return "$(_encoding_label(c, enc)) = $(_fmt(_channel_array(c, ps, enc, current_frame(ps))[sel.site...]))"
end
