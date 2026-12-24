# Small DOM builders for the sidebar. All Bonito widgets receive `Bonito.Styles`
# (invariant 6); every Observable listener is registered with the session or state.

section(title::AbstractString, children...; role::AbstractString = lowercase(title)) =
    DOM.div(DOM.h3(title), children...; class = "si-section", dataSiSection = role)

# A section that opens on a click. `note` stays readable while it is closed.
function fold_section(title::AbstractString, children...; role::AbstractString = lowercase(title), open::Bool = false, note = "")
    head = DOM.summary(DOM.h3(title), DOM.span(note; class = "si-label si-fold-note"))
    return DOM.details(head, DOM.div(children...; class = "si-fold-body"); class = "si-section si-fold", dataSiSection = role, (open ? (; open = true) : (;))...)
end

# `name` is an entry of `ICONS`, or an observable of one.
icon(name) = DOM.span(; class = "si-icon", dataIcon = name, ariaHidden = "true")

row(children...; nowrap::Bool = false) = DOM.div(children...; class = nowrap ? "si-row nowrap" : "si-row")
label(text; title::AbstractString = "") =
    isempty(title) ? DOM.span(text; class = "si-label") : DOM.span(text; class = "si-label", title = title)

"""Tooltip text for a symbol: description and unit metadata (empty when absent)."""
function symbol_tooltip(d::SymbolDescriptor)
    parts = String[]
    isempty(d.description) || push!(parts, d.description)
    isempty(d.unit) || push!(parts, "[$(d.unit)]")
    return join(parts, " ")
end
grow(child) = DOM.div(child; class = "si-grow")
message(obs; kind::AbstractString = "muted", role::AbstractString = "") =
    kind == "muted" ? DOM.div(obs; class = "si-msg si-msg-$kind", dataSiRole = role) :
    DOM.div(obs; class = "si-msg si-msg-$kind", dataSiRole = role, ariaLive = "polite")      # read out when it changes

btn(text::AbstractString, role::AbstractString; compact::Bool = false, title::AbstractString = text) =
    Bonito.Button(text; style = button_style(; compact), dataSiRole = role, title = title, (any(isletter, text) ? () : (; ariaLabel = title))...)     # a sign needs a name

# `name` is what a screen reader calls the control
dropdown(options::Vector{String}, role::AbstractString; name::AbstractString, index::Integer = 1) =
    Bonito.Dropdown(options; index = clamp(index, 1, max(1, length(options))), style = dropdown_style(), dataSiRole = role, ariaLabel = name)

textfield(value::AbstractString, role::AbstractString; name::AbstractString, placeholder::AbstractString = "", attributes...) =
    Bonito.TextField(String(value); style = input_style(), dataSiRole = role, placeholder = placeholder, ariaLabel = name, attributes...)

numberinput(value::Real, role::AbstractString; name::AbstractString) =
    Bonito.NumberInput(Float64(value); style = input_style(), dataSiRole = role, ariaLabel = name)

function slider(values::AbstractVector, role::AbstractString; name, value = first(values), attrs...)
    return Bonito.Slider(values; value, style = slider_style(), dataSiRole = role, ariaLabel = name, attrs...)
end

function diagnostics_dom(session, diags::Observable{Vector{DiagnosticItem}})
    return map(session, diags) do items
        DOM.div(
            [
                DOM.div(DOM.b(it.label), DOM.span(it.message); class = "si-diag-item", dataLevel = String(it.level))
                    for it in items
            ]...;
            class = "si-diag", dataSiRole = "diagnostics"
        )
    end
end
