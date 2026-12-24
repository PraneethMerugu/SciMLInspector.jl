"""
    SciMLInspectorCairoMakieExt

Static PNG/SVG snapshots of inspector views (`static_snapshot`, `save_snapshot`) for Typst/PDF
export, slides, and static documentation. Loaded with CairoMakie. Resolution follows
CairoMakie's screen configuration (`CairoMakie.activate!(px_per_unit = …)`).
"""
module SciMLInspectorCairoMakieExt

using CairoMakie: CairoMakie
using Makie: Makie
using SciMLInspector: SciMLInspector, StaticSnapshot

function _render(fig::Makie.Figure, mime::MIME)
    io = IOBuffer()
    # an explicit backend: the figure's live WGLMakie screen is left untouched
    show(io, mime, fig; backend = CairoMakie)
    return take!(io)
end

function render_static(fig::Makie.Figure, formats::Tuple)
    png = :png in formats ? _render(fig, MIME"image/png"()) : UInt8[]
    svg = :svg in formats ? String(_render(fig, MIME"image/svg+xml"())) : ""
    return StaticSnapshot(png, svg)
end

function __init__()
    SciMLInspector.STATIC_RENDERER[] = render_static
    return nothing
end

end
