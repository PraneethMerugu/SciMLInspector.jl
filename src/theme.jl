# Dark/light themes as CSS custom properties (`--si-*`) plus matching Makie colors.
# Invariant 6: every Bonito widget gets a `Bonito.Styles`, text contrast is >= 4.5:1.

"""
    InspectorTheme

Named palette shared by the HTML shell (as `--si-*` CSS variables) and the Makie figure.
All colors are `#rrggbb` strings. Construct with `InspectorTheme(:dark)` or
`InspectorTheme(:light)`, or build a custom one (the Slate extension maps `SLATE_PALETTES`).
"""
struct InspectorTheme
    name::Symbol
    bg::String
    surface::String
    surface2::String
    fg::String
    muted::String
    border::String
    accent::String
    danger::String
    warn::String
    ok::String
    plot_bg::String
    plot_fg::String
    grid::String
    series::Vector{String}
end

const _DARK = InspectorTheme(
    :dark, "#0f1117", "#171a22", "#232836", "#e6e9ef", "#aab2c3", "#3a4254", "#7cb3ff",
    "#ff8f8f", "#f5c451", "#62e08e", "#171a22", "#d5dae3", "#2a3040",
    ["#56b4e9", "#e69f00", "#2fd5a0", "#f0e442", "#ff7f9e", "#c39bff", "#ff9a5c", "#9ad0ff"],
)

const _LIGHT = InspectorTheme(
    :light, "#f4f6fa", "#ffffff", "#eef1f6", "#1b1f29", "#465062", "#c3ccd9", "#1d5fb8",
    "#b42318", "#8a5a00", "#17733a", "#ffffff", "#1b1f29", "#e3e7ee",
    ["#0072b2", "#c65d00", "#00866b", "#8f7a00", "#c2185b", "#6a3fb5", "#a14400", "#2f6db0"],
)

# Themes registered by extensions or users (e.g. the KaimonSlate palettes), by name.
const _EXTRA_THEMES = Dict{Symbol, InspectorTheme}()
const _THEMES_LOCK = ReentrantLock()

"""
    register_theme!(t::InspectorTheme) -> InspectorTheme

Make `t` available by name (`inspect(x; theme = t.name)`). The built-in `:dark` and `:light`
themes cannot be replaced.
"""
function register_theme!(t::InspectorTheme)
    t.name in (:dark, :light) && throw(ArgumentError("cannot replace the built-in :$(t.name) theme"))
    lock(() -> (_EXTRA_THEMES[t.name] = t), _THEMES_LOCK)
    return t
end

"""
    available_themes() -> Vector{Symbol}
"""
available_themes() = vcat([:dark, :light], sort!(collect(lock(() -> keys(_EXTRA_THEMES), _THEMES_LOCK))))

function InspectorTheme(name::Symbol)
    name === :dark && return _DARK
    name === :light && return _LIGHT
    t = lock(() -> get(_EXTRA_THEMES, name, nothing), _THEMES_LOCK)
    t === nothing || return t
    throw(ArgumentError("unknown theme :$name (available: $(join(available_themes(), ", ")))"))
end
InspectorTheme(t::InspectorTheme) = t
InspectorTheme(name::AbstractString) = InspectorTheme(Symbol(name))

is_dark(t::InspectorTheme) = _rel_luminance(t.bg) < 0.18

"""
    other_theme(current, base = current) -> InspectorTheme

Theme-toggle target: from `base` to the built-in theme of the opposite lightness, and back to
`base` from there.
"""
function other_theme(t::InspectorTheme, base::InspectorTheme = t)
    t.name !== base.name && return base
    return is_dark(t) ? _LIGHT : _DARK
end

"""
    InspectorTheme(name::Symbol, palette::NamedTuple)

Build a theme from a host palette with fields `bg, bg2, bg3, border, text, dim, accent, green,
red, gold` (optional `orange, purple, teal`), such as KaimonSlate's `SLATE_PALETTES`. Colors
that would miss WCAG AA against the palette background (4.5:1 for text, 3:1 for plot marks) are
blended toward the text color until they pass, so every derived theme meets the same contrast
bar as the built-in ones.
"""
function InspectorTheme(name::Symbol, p::NamedTuple)
    backgrounds = (p.bg, p.bg2, p.bg3)       # page, sections, widgets
    extreme = _rel_luminance(p.bg) < 0.18 ? "#ffffff" : "#000000"
    # text must pass against every background it is drawn on
    on_all(c, toward, r) = foldl((x, b) -> _ensure_contrast(x, b, toward, r), backgrounds; init = String(c))
    fg = on_all(p.text, extreme, 4.5)
    txt(c) = on_all(c, fg, 4.5)
    mark(c) = _ensure_contrast(c, p.bg2, fg, 3.0)
    series = String[mark(getproperty(p, k)) for k in (:accent, :orange, :green, :purple, :teal, :gold, :red) if hasproperty(p, k)]
    return InspectorTheme(
        name, p.bg, p.bg2, p.bg3, fg, txt(p.dim), p.border, txt(p.accent),
        txt(p.red), txt(p.gold), txt(p.green), p.bg2, fg, p.border, series,
    )
end

# --- WCAG 2.x contrast -------------------------------------------------------------------

function _hex_rgb(hex::AbstractString)
    h = lstrip(hex, '#')
    length(h) == 6 || throw(ArgumentError("expected #rrggbb color, got $hex"))
    return ntuple(i -> parse(Int, h[(2i - 1):(2i)]; base = 16) / 255, 3)
end

function _rel_luminance(hex::AbstractString)
    lin(c) = c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055)^2.4
    r, g, b = _hex_rgb(hex)
    return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
end

"""
    contrast_ratio(fg_hex, bg_hex) -> Float64

WCAG 2.x contrast ratio between two `#rrggbb` colors (1.0 to 21.0).
"""
function contrast_ratio(fg::AbstractString, bg::AbstractString)
    l1, l2 = _rel_luminance(fg), _rel_luminance(bg)
    hi, lo = max(l1, l2), min(l1, l2)
    return (hi + 0.05) / (lo + 0.05)
end

_rgb_hex(r, g, b) = "#" * join(string(round(Int, clamp(c, 0, 1) * 255); base = 16, pad = 2) for c in (r, g, b))

# Blend `c` toward `toward` in 5% steps until its contrast against `bg` reaches `min_ratio`.
function _ensure_contrast(c::AbstractString, bg::AbstractString, toward::AbstractString, min_ratio::Real)
    contrast_ratio(c, bg) >= min_ratio && return String(c)
    a, b = _hex_rgb(c), _hex_rgb(toward)
    for w in 0.05:0.05:1.0
        h = _rgb_hex((a .+ w .* (b .- a))...)
        contrast_ratio(h, bg) >= min_ratio && return h
    end
    return String(toward)
end

makie_color(hex::AbstractString, alpha::Real = 1) = Makie.RGBAf(_hex_rgb(hex)..., Float32(alpha))
series_color(t::InspectorTheme, k::Integer) = makie_color(t.series[mod1(k, length(t.series))])

# --- icons ------------------------------------------------------------------------------

# Line drawings on a 16 x 16 grid, used as masks so they take the color of the text.
const ICONS = (
    "clock" => "<circle cx='8' cy='8' r='6'/><path d='M8 4.5V8l2.5 1.5'/>",
    "target" => "<circle cx='8' cy='8' r='4.5'/><path d='M8 1v4M8 11v4M1 8h4M11 8h4'/>",
    "linked" => "<path d='M6 10l4-4M7 4.5L8.6 2.9a3.2 3.2 0 0 1 4.5 4.5L11.5 9M9 11.5l-1.6 1.6a3.2 3.2 0 0 1-4.5-4.5L4.5 7'/>",
    "unlinked" => "<path d='M8.2 3.3l.4-.4a3.2 3.2 0 0 1 4.5 4.5l-.4.4M7.8 12.7l-.4.4a3.2 3.2 0 0 1-4.5-4.5l.4-.4M2 2l12 12'/>",
    "eye" => "<path d='M1 8s2.5-4.5 7-4.5S15 8 15 8s-2.5 4.5-7 4.5S1 8 1 8z'/><circle cx='8' cy='8' r='2'/>",
    "eye-off" => "<path d='M1 8s2.5-4.5 7-4.5S15 8 15 8s-2.5 4.5-7 4.5S1 8 1 8zM2.5 14l11-12'/>",
    "pen" => "<path d='M2.5 13.5l1-3.5L11 2.5 13.5 5 6 12.5z'/>",
)
_icon_uri(paths) = "data:image/svg+xml," * replace(
    "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 16 16' fill='none' stroke='black' stroke-width='1.6' stroke-linecap='round' stroke-linejoin='round'>$paths</svg>",
    "<" => "%3C", ">" => "%3E", " " => "%20",
)

# --- CSS -------------------------------------------------------------------------------

function _theme_vars(t::InspectorTheme)
    return join(
        [
            "--si-bg:$(t.bg)", "--si-surface:$(t.surface)", "--si-surface2:$(t.surface2)",
            "--si-fg:$(t.fg)", "--si-muted:$(t.muted)", "--si-border:$(t.border)",
            "--si-accent:$(t.accent)", "--si-danger:$(t.danger)", "--si-warn:$(t.warn)",
            "--si-ok:$(t.ok)",
            "--bonito-widget-bg:$(t.surface2)", "--bonito-widget-fg:$(t.fg)",
            "--bonito-widget-border:$(t.border)", "--bonito-widget-hover-bg:$(t.border)",
            "--bonito-widget-muted-bg:$(t.surface2)", "--bonito-widget-accent:$(t.accent)",
            "accent-color:$(t.accent)",
            "color-scheme:$(is_dark(t) ? "dark" : "light")",
        ], ";"
    )
end

"""
    inspector_css(themes = (InspectorTheme(:dark), InspectorTheme(:light))) -> String

Stylesheet for the inspector shell. Each theme is scoped by `.si-root[data-theme=...]`, so a
theme switch only flips one attribute.
"""
function inspector_css(themes = (_DARK, _LIGHT))
    io = IOBuffer()
    for t in themes
        println(io, ".si-root[data-theme=\"$(t.name)\"]{", _theme_vars(t), "}")
    end
    print(
        io, """
        .si-root{background:var(--si-bg);color:var(--si-fg);font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;font-size:13px;display:flex;flex-direction:column;gap:10px;padding:12px;box-sizing:border-box;width:100%;max-width:100%;min-width:0;overflow-x:clip;border-radius:10px}
        .si-root *,.si-root *::before,.si-root *::after{box-sizing:border-box}
        .si-header{display:flex;align-items:center;gap:10px;flex-wrap:wrap;min-width:0}
        .si-title{font-weight:700;font-size:15px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;min-width:0;flex:1 1 auto}
        .si-pill{display:inline-flex;align-items:center;gap:4px;padding:2px 10px;border-radius:999px;border:1px solid var(--si-border);font-size:12px;font-weight:700;white-space:nowrap;background:var(--si-surface);color:var(--si-fg)}
        .si-pill[data-state="running"]{color:var(--si-ok);border-color:var(--si-ok)}
        .si-pill[data-state="paused"]{color:var(--si-warn);border-color:var(--si-warn)}
        .si-pill[data-state="breakpoint"],.si-pill[data-state="error"]{color:var(--si-danger);border-color:var(--si-danger)}
        .si-pill[data-state="finished"]{color:var(--si-muted)}
        .si-main{display:flex;flex-wrap:wrap;gap:14px;align-items:flex-start;min-width:0;max-width:100%}
        .si-canvas{flex:1 1 100%;width:100%;max-width:100%;min-width:0;overflow:hidden;border:1px solid var(--si-border);border-radius:8px;background:var(--si-surface)}
        .si-sidebar{flex:1 1 300px;max-width:520px;min-width:0;display:flex;flex-direction:column;gap:10px}
        .si-bar{display:flex;align-items:center;gap:8px;position:sticky;bottom:0;z-index:5;margin:0 -12px -12px;padding:8px 12px;background:var(--si-surface);border-top:1px solid var(--si-border)}
        .si-bar .si-bar-button{height:36px;min-width:44px;padding:1px 14px;font-weight:700}
        .si-sidebar>[data-si-section="parameters"]{order:-1}
        .si-root{container-type:inline-size}
        @container (min-width: 880px) {
          .si-main{flex-wrap:nowrap}
          /* as high as the plots, with its own scrollbar: plots and controls stay in view together */
          .si-main{align-items:stretch}
          .si-canvas{flex:1 1 0;align-self:flex-start}
          .si-sidebar{flex:0 0 312px;contain:size;overflow-y:auto;scrollbar-gutter:stable;scrollbar-width:thin;padding-right:2px}
          .si-sidebar>[data-si-section="parameters"]{order:0}
          .si-bar{display:none}
        }
        .si-root :focus-visible{outline:2px solid var(--si-accent);outline-offset:1px}
        .si-sidebar>.si-section{flex:none}
        .si-section{border:1px solid var(--si-border);border-radius:8px;padding:8px;background:var(--si-surface);display:flex;flex-direction:column;gap:6px;min-width:0}
        .si-group{font-weight:700;margin-top:4px;border-bottom:1px solid var(--si-border)}
        .si-section h3{margin:0;font-size:11px;letter-spacing:.06em;text-transform:uppercase;color:var(--si-muted);font-weight:700}
        .si-fold{display:block}
        .si-fold>summary{display:flex;align-items:center;gap:8px;min-width:0;min-height:24px;margin:-4px 0;cursor:pointer;list-style:none}
        .si-fold>summary::-webkit-details-marker{display:none}
        .si-fold>summary::before{content:"▸";width:10px;color:var(--si-muted)}
        .si-fold[open]>summary::before{content:"▾"}
        .si-fold-note{flex:1 1 0;min-width:0;text-align:right;overflow:hidden;text-overflow:ellipsis}
        .si-fold-body{display:flex;flex-direction:column;gap:6px;min-width:0;padding-top:8px}
        .si-root[data-si-page="1"]{border-radius:0}
        .si-row{display:flex;gap:6px;align-items:center;flex-wrap:wrap;min-width:0}
        .si-row.nowrap{flex-wrap:nowrap}
        .si-label{font-size:12px;color:var(--si-muted);white-space:nowrap}
        .si-grow{flex:1 1 0;min-width:0}
        .si-pre{margin:0;padding:6px;border:1px solid var(--si-border);border-radius:6px;font-size:11px;white-space:pre-wrap;word-break:break-word;max-height:220px;overflow:auto;background:var(--si-bg);color:var(--si-fg)}
        .si-msg{font-size:12px;min-height:0;word-break:break-word}
        .si-msg:empty{display:none}
        .si-section .si-msg:has(>:only-child:empty){margin-top:-6px}      /* no gap for a message that says nothing */
        .si-msg-error{color:var(--si-danger)}
        .si-msg-warn{color:var(--si-warn)}
        .si-msg-ok{color:var(--si-ok)}
        .si-msg-muted{color:var(--si-muted)}
        .si-diag{display:flex;flex-direction:column;gap:3px;font-size:12px}
        .si-diag-item{display:flex;gap:6px;align-items:baseline;min-width:0}
        .si-diag-item>b{white-space:nowrap}
        .si-diag-item>span{min-width:0;word-break:break-word}
        .si-diag-item[data-level="ok"]>b{color:var(--si-ok)}
        .si-diag-item[data-level="info"]>b{color:var(--si-accent)}
        .si-diag-item[data-level="warn"]>b{color:var(--si-warn)}
        .si-diag-item[data-level="error"]>b{color:var(--si-danger)}
        .si-legend{display:flex;flex-wrap:wrap;gap:4px 10px;font-size:12px}
        .si-swatch{display:inline-block;flex:none;width:10px;height:10px;border-radius:2px;margin-right:4px;vertical-align:middle}
        .si-items{display:flex;flex-direction:column;gap:6px}
        .si-item{display:flex;flex-direction:column;gap:2px;min-width:0;padding:4px 6px;border:1px solid var(--si-border);border-radius:6px}
        .si-item[data-active="1"]{border-color:var(--si-accent)}
        .si-item[data-visible="0"][data-edited="0"] .si-swatch{opacity:.25}
        .si-item>.si-row>button:not([data-si-item-name]),.si-item .si-badge{flex:none}
        .si-item [data-si-item-name]{min-width:24px;white-space:normal!important;overflow-wrap:anywhere;text-align:left}
        .si-name{min-width:0;width:100%;height:24px;padding:2px 6px;background:var(--si-bg);color:var(--si-fg);border:1px solid var(--si-accent);border-radius:5px;font:inherit;font-size:12px;font-weight:600}
        .si-item-source{font-size:11px;color:var(--si-muted);word-break:break-word}
        .si-badge{font-size:11px;font-weight:700;white-space:nowrap;color:var(--si-muted)}
        .si-badge[data-level="Exact"]{color:var(--si-ok)}
        .si-badge[data-level="Unverified"]{color:var(--si-muted)}
        .si-badge:is([data-level="AssumedOptions"],[data-level="SameDistribution"],[data-level="FromTime"]){color:var(--si-warn)}
        .si-badge[data-level="NotReproducible"]{color:var(--si-danger)}
        .si-fork{display:flex;flex-direction:column;gap:6px;min-width:0;padding:8px;border:1px solid var(--si-accent);border-radius:6px}
        .si-fork[data-open="0"]{display:none}
        .si-stack{display:flex;flex-direction:column;gap:8px;min-width:0}
        .si-param>.si-msg:has(>:only-child:empty){margin-top:0}
        .si-solve{min-height:24px}
        .si-solve>.si-label{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
        .si-solve[data-check="0"] [data-si-solve="check"],.si-solve [data-si-solve="cancel"],.si-solve[data-edited="0"] :is([data-si-solve="reset"],[data-si-solve="keep"]){display:none}
        .si-solve:is([data-state="solving"],[data-state="checking"]) [data-si-solve="cancel"]{display:inline-block;animation:si-appear .01s linear .3s both}
        .si-solve-detail{color:var(--si-muted)}
        .si-solve-detail[data-level="error"]{color:var(--si-danger)}
        .si-solve-detail[data-level="warn"]{color:var(--si-warn)}
        .si-solve-detail:empty,.si-solve-detail:has(>:only-child:empty){display:none}
        .si-sliders{margin:0;padding:0;border:0}
        .si-sliders:disabled{opacity:.55}
        .si-solve:is([data-state="failed"],[data-state="rejected"],[data-state="timeout"])>.si-label{color:var(--si-danger)}
        @keyframes si-appear{from{opacity:0}to{opacity:1}}
        .si-initial>summary{cursor:pointer}
        .si-fork-params{display:flex;flex-direction:column;gap:4px;max-height:220px;overflow:auto}
        .si-stage{position:relative;width:100%;min-width:0;transition:opacity .15s}
        .si-stage[data-busy="1"]{opacity:.25;transition-delay:.15s}
        .si-figure,.si-drawing{position:absolute;inset:0;overflow:hidden}
        .si-plot-grid{position:absolute;inset:0;display:grid;pointer-events:none}
        .si-plot{border:1px solid var(--si-border);border-radius:8px;min-width:0;min-height:0;overflow:hidden}
        .si-plot[data-selected="1"]{border-color:var(--si-accent)}
        .si-plot-head{display:flex;align-items:center;gap:6px;padding:0 6px;min-width:0;pointer-events:auto;cursor:pointer;background:var(--si-surface);border-bottom:1px solid var(--si-border);font-size:12px}
        .si-plot-type{flex:0 1 auto;min-width:60px;max-width:150px;background:var(--si-surface2);color:var(--si-fg);border:1px solid var(--si-border);border-radius:5px;padding:2px 4px;height:24px;font:inherit;font-size:12px;font-weight:700}
        .si-plot-legend{flex:1 1 0;min-width:0;overflow:hidden;max-height:16px}
        .si-plot-head>b,.si-plot-head>.si-chip{flex:none}
        .si-plot-head>.si-chip{padding:1px 5px}
        .si-plot-legend .si-legend{line-height:14px}
        .si-plot-legend .si-legend>span{max-width:100%;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
        .si-plot-head[data-below="1"]{flex-wrap:wrap;align-content:flex-start;gap:4px 6px;padding-top:4px}
        .si-plot-head[data-below="1"] .si-plot-legend{order:1;flex:1 0 100%;max-height:none}
        .si-plot-head[data-below="1"] .si-plot-type{flex:1 1 60px;margin-right:auto}
        .si-plot-settings{display:flex;flex-direction:column;gap:6px;min-width:0}
        .si-plot-settings[data-selected="0"]{display:none}
        .si-chip{background:var(--si-surface2);color:var(--si-fg);border:1px solid var(--si-border);border-radius:5px;padding:1px 6px;font:inherit;font-size:12px;line-height:20px;height:24px;min-width:24px;cursor:pointer;white-space:nowrap}
        .si-icon{display:inline-block;width:14px;height:14px;background:currentColor;vertical-align:-2px;-webkit-mask:var(--si-icon) center/contain no-repeat;mask:var(--si-icon) center/contain no-repeat}
        .si-icon+.si-icon{margin-left:3px;width:12px;height:12px}
        $(join((".si-icon[data-icon=\"$name\"]{--si-icon:url(\"$(_icon_uri(paths))\")}" for (name, paths) in ICONS), "\n        "))
        .si-chip[aria-pressed="true"]{border-color:var(--si-accent);color:var(--si-accent)}
        .si-chip[aria-disabled="true"]{color:var(--si-muted);border-style:dashed;cursor:default}
        .si-add{display:flex;flex-wrap:wrap;align-items:center;gap:6px;padding:8px;border-top:1px solid var(--si-border);font-size:12px;min-width:0}
        /* over the plots, so the page does not grow while a plot is made */
        .si-canvas{position:relative}
        [data-si-role="plot-busy"]{position:absolute;top:44px;left:50%;transform:translateX(-50%);z-index:4;padding:4px 12px;background:var(--si-surface2);border:1px solid var(--si-border);border-radius:999px;font-weight:700}
        [data-si-role="plot-busy"]:has(>:only-child:empty){display:none}
        /* the reasons are also at the buttons */
        @media (max-height: 820px) and (min-width: 900px){.si-add>.si-wrap{display:none}}
        .si-add>b{color:var(--si-accent)}
        .si-wrap{white-space:normal;min-width:0}
        .si-link{min-height:24px;background:none;border:none;color:var(--si-fg);font:inherit;font-size:12px;text-align:left;cursor:pointer;padding:0;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
        .si-condition,.si-member{border:1px solid transparent;border-radius:6px;padding:0 4px;min-width:0}
        .si-condition .si-swatch{box-shadow:0 0 0 1px var(--si-muted)}       /* the ends of a color map come close to the background */
        .si-condition[data-visible="0"] .si-swatch{opacity:.25}
        .si-member{padding-left:30px}
        .si-condition[data-active="1"],.si-member[data-active="1"]{border-color:var(--si-accent)}
        .si-param{display:flex;flex-direction:column;gap:2px;min-width:0}
        """
    )
    return String(take!(io))
end

# --- Bonito widget styles (invariant 6: always `Bonito.Styles`) -------------------------

const _WIDGET_BASE = (
    "background-color" => "var(--si-surface2)",
    "color" => "var(--si-fg)",
    "border" => "1px solid var(--si-border)",
    "border-radius" => "5px",
    "margin" => "0",
    "font-family" => "inherit",
    "font-size" => "12px",
    "box-shadow" => "none",
)

function button_style(; compact::Bool = false)
    return Bonito.Styles(
        Bonito.CSS(
            _WIDGET_BASE...,
            "white-space" => "nowrap",
            "padding" => compact ? "2px 7px" : "4px 10px",
            "min-height" => "24px",            # large enough to hit
            "min-width" => "24px",
            "line-height" => "1.25",
            "font-weight" => "600",
            "cursor" => "pointer",
        ),
        Bonito.CSS(":hover", "background-color" => "var(--si-border)"),
        Bonito.CSS(":focus-visible", "outline" => "2px solid var(--si-accent)", "outline-offset" => "1px"),
    )
end

function dropdown_style()
    return Bonito.Styles(
        Bonito.CSS(
            _WIDGET_BASE...,
            "width" => "100%",
            "max-width" => "100%",
            "min-width" => "0",
            "padding" => "3px 6px",
            "min-height" => "24px",
            "box-sizing" => "border-box",
            "overflow" => "hidden",
            "text-overflow" => "ellipsis",
            "white-space" => "nowrap",
            "cursor" => "pointer",
        ),
    )
end

function input_style()
    return Bonito.Styles(
        Bonito.CSS(
            _WIDGET_BASE...,
            "width" => "100%",
            "max-width" => "100%",
            "min-width" => "0",
            "padding" => "3px 6px",
            "min-height" => "24px",
            "box-sizing" => "border-box",
        ),
    )
end

function slider_style()
    return Bonito.Styles(
        Bonito.CSS(
            "width" => "100%",
            "max-width" => "100%",
            "min-width" => "0",
            "margin" => "0",
            "height" => "24px",
            "box-sizing" => "border-box",
            "accent-color" => "var(--si-accent)",
        ),
    )
end

function checkbox_style()
    return Bonito.Styles(Bonito.CSS("margin" => "0", "accent-color" => "var(--si-accent)"))
end

# Inline SVG favicon so headless audits see zero `/favicon.ico` 404s (invariant 6).
const FAVICON_SVG = """<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32"><rect width="32" height="32" rx="6" fill="#171a22"/><path d="M5 22 C10 6, 16 6, 19 16 S27 26, 28 9" fill="none" stroke="#56b4e9" stroke-width="3" stroke-linecap="round"/><circle cx="19" cy="16" r="3" fill="#e69f00"/></svg>"""

function favicon_data_uri()
    io = IOBuffer()
    for c in FAVICON_SVG
        if c == '#'
            print(io, "%23")
        elseif c == '"'
            print(io, '\'')
        elseif c == '<'
            print(io, "%3C")
        elseif c == '>'
            print(io, "%3E")
        else
            print(io, c)
        end
    end
    return "data:image/svg+xml," * String(take!(io))
end

# --- Makie figure styling --------------------------------------------------------------

"""
    style_axis!(ax, theme)

Restyle a Makie `Axis`, `Axis3`, or `Colorbar` for `theme`. Used at mount time and on theme
switches (attributes are observables, so WGLMakie updates in place).
"""
function style_axis!(ax::Makie.Axis, t::InspectorTheme)
    fg = makie_color(t.plot_fg)
    ax.backgroundcolor[] = makie_color(t.plot_bg)
    for a in (:titlecolor, :subtitlecolor, :xlabelcolor, :ylabelcolor, :xticklabelcolor, :yticklabelcolor)
        getproperty(ax, a)[] = fg
    end
    for a in (:bottomspinecolor, :leftspinecolor, :topspinecolor, :rightspinecolor, :xtickcolor, :ytickcolor)
        getproperty(ax, a)[] = makie_color(t.border)
    end
    ax.xgridcolor[] = makie_color(t.grid)
    ax.ygridcolor[] = makie_color(t.grid)
    return ax
end

function style_axis!(ax::Makie.Axis3, t::InspectorTheme)
    fg = makie_color(t.plot_fg)
    for a in (:titlecolor, :xlabelcolor, :ylabelcolor, :zlabelcolor, :xticklabelcolor, :yticklabelcolor, :zticklabelcolor)
        getproperty(ax, a)[] = fg
    end
    for a in (:xgridcolor, :ygridcolor, :zgridcolor)
        getproperty(ax, a)[] = makie_color(t.grid)
    end
    for a in (:xspinecolor_1, :yspinecolor_1, :zspinecolor_1, :xspinecolor_2, :yspinecolor_2, :zspinecolor_2, :xspinecolor_3, :yspinecolor_3, :zspinecolor_3)
        hasproperty(ax, a) && (getproperty(ax, a)[] = makie_color(t.border))
    end
    return ax
end

function style_axis!(cb::Makie.Colorbar, t::InspectorTheme)
    fg = makie_color(t.plot_fg)
    cb.labelcolor[] = fg
    cb.ticklabelcolor[] = fg
    cb.tickcolor[] = makie_color(t.border)
    cb.topspinecolor[] = makie_color(t.border)
    cb.bottomspinecolor[] = makie_color(t.border)
    cb.leftspinecolor[] = makie_color(t.border)
    cb.rightspinecolor[] = makie_color(t.border)
    return cb
end

style_axis!(::Any, ::InspectorTheme) = nothing
