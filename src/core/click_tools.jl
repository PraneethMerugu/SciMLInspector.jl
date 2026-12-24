# Click tools: what a click in a plot does. A tool is a type, so it can say when it applies and
# domain packages can add their own.

"""
    AbstractClickTool

What a click does. Methods: [`tool_label`](@ref), [`tool_applies`](@ref), [`apply_tool!`](@ref);
a canvas offers tools through [`available_tools`](@ref).
"""
abstract type AbstractClickTool end

"""
    InspectTool()

Select what was clicked, and move the clock to its time.
"""
struct InspectTool <: AbstractClickTool end

"""
    PerturbStateTool()

Set the two projected states of the steered run to the clicked point, at its current time.
"""
struct PerturbStateTool <: AbstractClickTool end

"""
    SetInitialConditionTool()

Restart the steered run from its first time with the two projected states at the clicked point.
"""
struct SetInitialConditionTool <: AbstractClickTool end

"""
    PulseSiteTool()

Add a pulse of one data range at the clicked site of a field.
"""
struct PulseSiteTool <: AbstractClickTool end

"""
    Click(selection, position)

A click in a plot: what [`pick_at`](@ref) found there and the data-space position.
"""
struct Click
    selection::AbstractSelection
    position::Vector{Float64}
end

"""
    ToolOutcome(message, events...; applied = true)

What a tool did: a line for the UI and the provenance events to log. With `applied = false`
nothing changed (the message says why) and nothing is logged.
"""
struct ToolOutcome
    message::String
    events::Vector{AbstractProvenanceEvent}
    applied::Bool
end
ToolOutcome(message::AbstractString, events::AbstractProvenanceEvent...; applied::Bool = true) =
    ToolOutcome(String(message), AbstractProvenanceEvent[events...], applied)

"""
    tool_label(tool) -> String

Menu entry of a tool.
"""
function tool_label end
tool_label(::InspectTool) = "Inspect"
tool_label(::PerturbStateTool) = "Perturb state"
tool_label(::SetInitialConditionTool) = "Set initial condition"
tool_label(::PulseSiteTool) = "Pulse site"

"""
    available_tools(canvas, adapter) -> Vector{AbstractClickTool}

Tools the menu lists for a plot of this run, whether or not they apply right now
([`tool_applies`](@ref) decides that and gives the reason).
"""
available_tools(::AbstractDomainCanvas, ::AbstractRunAdapter) = AbstractClickTool[InspectTool()]

"""
    tool_applies(tool, canvas, item) -> Availability

Whether a click with `tool` can do something now, or the reason why not.
"""
tool_applies(::AbstractClickTool, ::AbstractDomainCanvas, ::AbstractItem) = available()

"""
    apply_tool!(tool, item, canvas, click::Click) -> ToolOutcome

Do what the tool does to the live `item`. It runs paused, with the controller's lock held; the
controller then logs the events of the outcome, so exports replay them.
"""
function apply_tool! end

pick_at(::AbstractDomainCanvas, state, pos) = NoSelection()
