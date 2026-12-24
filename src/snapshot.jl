# Static snapshots for documents and slides (DESIGN.md §5.3, Milestone 3).
#
# The live view is deliberately NOT `showable` as an image: hosts such as KaimonSlate rank
# `image/png` above `text/html`, so advertising an image would replace the interactive
# inspector. `static_snapshot(view)` returns a separate value that shows as PNG and SVG.
# Rendering needs CairoMakie (`SciMLInspectorCairoMakieExt` installs the renderer); live host
# capture uses `window.__slateSnapshot` instead (see cell_page.jl).

"""
    StaticSnapshot

PNG and SVG renderings of an inspector figure at the moment of capture. Displays as
`image/png` / `image/svg+xml` (Typst/PDF export, slides, static documentation).
"""
struct StaticSnapshot
    png::Vector{UInt8}
    svg::String
end

Base.showable(::MIME"image/png", s::StaticSnapshot) = !isempty(s.png)
Base.showable(::MIME"image/svg+xml", s::StaticSnapshot) = !isempty(s.svg)
Base.show(io::IO, ::MIME"image/png", s::StaticSnapshot) = (write(io, s.png); nothing)
Base.show(io::IO, ::MIME"image/svg+xml", s::StaticSnapshot) = (write(io, s.svg); nothing)
Base.show(io::IO, s::StaticSnapshot) =
    print(io, "StaticSnapshot(png = ", length(s.png), " bytes, svg = ", ncodeunits(s.svg), " bytes)")

# (figure, formats::Tuple) -> StaticSnapshot; installed by the CairoMakie extension
const STATIC_RENDERER = Ref{Any}(nothing)

"""
    static_snapshot(view::InspectorView; formats = (:png, :svg), theme = nothing, size = nothing) -> StaticSnapshot

Render all plots of the view (of its first page) as they are now with CairoMakie, in a figure of its own: the
page is not touched. `theme` (such as `:light` for print) and `size` replace those of the view. Requires `using CairoMakie`;
resolution follows CairoMakie's configuration (`CairoMakie.activate!(px_per_unit = …)`).
"""
function static_snapshot(v::InspectorView; formats = (:png, :svg), theme = nothing, size = nothing)
    isopen(v) || throw(ArgumentError("this view is closed: its notebook cell ran again, or `close` was called"))
    r = STATIC_RENDERER[]
    r === nothing && throw(ArgumentError("static_snapshot needs CairoMakie: run `using CairoMakie` first"))
    all(in((:png, :svg)), formats) || throw(ArgumentError("formats must be a subset of (:png, :svg)"))
    locked(f) = v.controller === nothing ? f() : lock(f, v.controller.lock)
    return locked() do
        st = _static_session(v.state, theme === nothing ? v.state.theme[] : InspectorTheme(theme), something(size, Tuple(v.figure.scene.viewport[].widths)))
        try
            r(st.figure, Tuple(formats))
        finally
            close_state!(st)
        end
    end
end

# The same runs and arrangement in a new figure without room for the page's headers. What the page shows
# there and in the item list, the legends and the names of the other runs, is drawn into the figure.
function _static_session(from::SessionState, theme::InspectorTheme, size)
    st = SessionState(first(from.items) |> run_adapter; theme)
    st.static = true
    st.items = copy(from.items)
    merge!(st.appearances, from.appearances)
    w = workspace_spec(from)
    # exactly the clock of the view, also while it follows a live run
    st.active_item.val, st.adapter, st.cursor.val = from.active_item[], from.adapter, from.cursor[]
    mount_workspace!(st, WorkspaceSpec(w; items = (), active = nothing, cursor = nothing); size)
    cells, _, _ = layout_cells(st.layout, length(st.plots); st.narrow)
    for (ps, c) in zip(st.plots, cells)
        items = legend_items(ps.canvas, ps)
        isempty(items) && continue
        ps.slot.alignmode[] = Makie.Outside(10, 10, 8, STATIC_LEGEND + 8)
        text = Makie.rich((Makie.rich(Makie.rich("■ "; color), label * "    ") for (color, label, _) in items)...)
        Makie.Label(
            st.figure.layout[c.rows, c.cols], text; color = makie_color(theme.plot_fg), fontsize = 13, halign = :left, valign = :top,
            tellwidth = false, tellheight = false, padding = (14, 0, 0, 6),
        )
    end
    return st
end
const STATIC_LEGEND = 20

"""
    save_snapshot(path, view; theme = nothing, size = nothing) -> path

Write a `.png` or `.svg` snapshot of `view` (format from the file extension), see [`static_snapshot`](@ref).
"""
function save_snapshot(path::AbstractString, v::InspectorView; kwargs...)
    ext = lowercase(splitext(path)[2])
    ext in (".png", ".svg") || throw(ArgumentError("snapshot path must end in .png or .svg"))
    s = static_snapshot(v; formats = (ext == ".png" ? :png : :svg,), kwargs...)
    ext == ".png" ? write(path, s.png) : write(path, s.svg)
    return path
end
