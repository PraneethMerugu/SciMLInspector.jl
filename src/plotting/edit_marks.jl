# Marks on a time axis where a run was edited: a small triangle at the upper edge, with a label where there is room.

struct EditMark
    t::Float32
    label::String
    color::Makie.RGBAf
end
const MARK_STRIP_PX = 18        # height the marks and their labels take below the upper edge
const MARK_CHAR_PX = 6.7        # width of a character of a label, about

# The margins of an axis `px` pixels high, below and above its curves: with marks, a strip above is left to them.
function _marks_margin(marks::Vector{EditMark}, px::Real)
    least = 0.05f0
    isempty(marks) && return (least, least)
    part = clamp(MARK_STRIP_PX / max(px, 1), 0, 0.4)
    return (least, max(least, Float32(part * (1 + least) / (1 - part))))
end

# Which labels fit between their mark and the next one, on an axis `px` pixels wide that shows `lo` to `hi`.
function _labels_that_fit(marks::Vector{EditMark}, lo::Real, hi::Real, px::Real)
    at(m) = (m.t - lo) / (hi - lo) * px
    return map(eachindex(marks)) do k
        stop = k == lastindex(marks) ? px : min(px, at(marks[k + 1]) - 4)
        at(marks[k]) >= 0 && at(marks[k]) + 10 + MARK_CHAR_PX * textwidth(marks[k].label) <= stop
    end
end

# Draw the `edits` of the frame of plot `p` as its children. They follow the limits of the axis and do not set them.
function _draw_edit_marks!(p::Makie.Plot)
    Makie.add_axis_limits!(p)
    Makie.ComputePipeline.add_input!(p.attributes, :axis_viewport, Makie.parent_scene(p).compute.viewport)
    map!(p, [:series, :visible, :axis_limits, :axis_viewport], [:edit_at, :edit_color, :edits_on, :label_at, :label_text, :label_color, :labels_on]) do f, visible, lims, view
        ms, on = f.edits, visible && !isempty(f.edits)
        on || return (copy(_NAN_LINE), [NO_COLOR], false, copy(_NAN_LINE), [" "], [NO_COLOR], false)
        (x0, y0), (w, h), (px, height) = lims.origin, lims.widths, view.widths
        y = y0 + h * (1 - 7 / max(height, 14))      # seven pixels below the edge
        at = [Makie.Point2f(m.t, y) for m in ms]
        fit = findall(_labels_that_fit(ms, x0, x0 + w, px))
        isempty(fit) && return (at, [m.color for m in ms], true, copy(_NAN_LINE), [" "], [NO_COLOR], false)
        return (at, [m.color for m in ms], true, at[fit], [m.label for m in ms[fit]], [m.color for m in ms[fit]], true)
    end
    Makie.scatter!(p, p.edit_at; marker = :dtriangle, markersize = 9, color = p.edit_color, visible = p.edits_on)
    Makie.text!(p, p.label_at; text = p.label_text, fontsize = 11, align = (:left, :center), offset = (8, 0), color = p.label_color, visible = p.labels_on)
    return p
end
