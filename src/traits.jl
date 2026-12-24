# The five plugin traits (DESIGN.md §3) and the small value types they exchange.
# Every generic function here is the public contract a domain package extends.

# ---------------------------------------------------------------------------------------
# Shared value types
# ---------------------------------------------------------------------------------------

"""
    SymbolDescriptor(name, key, kind; tunable = false, label = string(name))

One inspectable quantity of a run.

- `name::Symbol`: the identifier used in expressions and UI (`:x`, `Symbol("u[1]")`).
- `key`: what the adapter needs to fetch the value (an SII symbol, an integer state index,
  a parameter path, ...). Opaque to everything except the owning adapter.
- `kind::Symbol`: `:state`, `:observed`, `:parameter`, `:independent`, `:field`, `:derived`,
  `:metric`, or `:expr` for an expression in the `idxs` of a plot (made by the package, not by adapters).
- `tunable::Bool`: `true` for scalar parameters that `LiveController` may change.
- `label::String`: display name.
- `description::String`, `unit::String`: model metadata (filled by `SciMLInspectorMTKExt`
  from ModelingToolkit variable metadata; empty otherwise).
"""
struct SymbolDescriptor
    name::Symbol
    key::Any
    kind::Symbol
    tunable::Bool
    label::String
    description::String
    unit::String
end

function SymbolDescriptor(
        name::Symbol, key, kind::Symbol; tunable::Bool = false, label::AbstractString = String(name),
        description::AbstractString = "", unit::AbstractString = ""
    )
    return SymbolDescriptor(name, key, kind, tunable, String(label), String(description), String(unit))
end

Base.:(==)(a::SymbolDescriptor, b::SymbolDescriptor) = a.name === b.name && a.kind === b.kind && isequal(a.key, b.key)
Base.hash(d::SymbolDescriptor, h::UInt) = hash((d.name, d.kind, d.key), h)

"""
    DiagnosticItem(level, label, message)

One entry of the diagnostics HUD. `level` is `:ok`, `:info`, `:warn`, or `:error`.
"""
struct DiagnosticItem
    level::Symbol
    label::String
    message::String
    function DiagnosticItem(level::Symbol, label::AbstractString, message::AbstractString)
        level in (:ok, :info, :warn, :error) ||
            throw(ArgumentError("DiagnosticItem level must be :ok, :info, :warn or :error; got :$level"))
        return new(level, String(label), String(message))
    end
end

"""
    EncodingSpec(id, label; categorical = false, computed = false)

A color/value encoding offered by a canvas. `computed = true` marks a derived channel whose
data must be populated before the encoding is activated (DESIGN.md §6, invariant 3).
`categorical = true` means the colorbar shows labelled discrete ticks (invariant 4).
"""
struct EncodingSpec
    id::Symbol
    label::String
    categorical::Bool
    computed::Bool
end

function EncodingSpec(id::Symbol, label::AbstractString; categorical::Bool = false, computed::Bool = false)
    return EncodingSpec(id, String(label), categorical, computed)
end

# ---------------------------------------------------------------------------------------
# Trait 1: AbstractRunAdapter
# ---------------------------------------------------------------------------------------

"""
    AbstractRunAdapter

Normalizes an inspectable object (solution, integrator, ensemble, domain wrapper) into frames.
Required methods: [`frame_count`](@ref), [`run_times`](@ref), [`inspectable_symbols`](@ref),
[`evaluate_symbol`](@ref). Optional: [`time_label`](@ref), [`default_series`](@ref), [`state_at`](@ref),
[`plot_kinds`](@ref), [`default_workspace`](@ref), [`domain_diagnostics`](@ref), and for exports
[`export_solve`](@ref), [`export_packages`](@ref) and [`run_faithfulness`](@ref).
"""
abstract type AbstractRunAdapter end

"""
    frame_count(adapter) -> Int

Number of inspectable frames (saved time points, live history length, or 1 for summaries).
"""
function frame_count end

"""
    run_times(adapter) -> AbstractVector

The independent-variable value of every frame (simulation time `t`, step index, MCS, ...).
"""
function run_times end

"""
    time_label(adapter) -> String

Axis label for [`run_times`](@ref). Defaults to `"t"`.
"""
time_label(::AbstractRunAdapter) = "t"

"""
    inspectable_symbols(adapter) -> Vector{SymbolDescriptor}

Catalog of states, observed quantities, parameters, and domain fields.
"""
function inspectable_symbols end

"""
    evaluate_symbol(adapter, desc::SymbolDescriptor, frame::Integer; entity = nothing)

Value of `desc` at `frame`: a scalar, or an array for `:field` symbols / per-entity values.
"""
function evaluate_symbol end

"""
    state_at(adapter, frame::Integer)

The recorded state of a frame, such as `u` of a solver. Canvases, selections and click tools that work on
both saved and live runs read it.
"""
function state_at end

"""
    default_series(adapter) -> Vector{SymbolDescriptor}

Initial time-series selection. Defaults to up to six named state/observed scalars.
"""
function default_series(a::AbstractRunAdapter)
    syms = inspectable_symbols(a)
    picks = filter(d -> d.kind in (:observed, :state, :derived, :metric), syms)
    return picks[1:min(end, 6)]
end

"""
    parameter_symbols(adapter) -> Vector{SymbolDescriptor}

Parameters of the run (subset of [`inspectable_symbols`](@ref)).
"""
parameter_descriptors(a::AbstractRunAdapter) = filter(d -> d.kind === :parameter, inspectable_symbols(a))
state_descriptors(a::AbstractRunAdapter) = filter(d -> d.kind === :state, inspectable_symbols(a))

# ---------------------------------------------------------------------------------------
# Trait 2: AbstractDomainCanvas
# ---------------------------------------------------------------------------------------

"""
    AbstractDomainCanvas

A mounted plot. Required methods: [`mount_canvas!`](@ref), [`canvas_axes`](@ref),
[`canvas_spec`](@ref), [`available_encodings`](@ref), [`apply_encoding!`](@ref). Optional:
[`pick_at`](@ref), [`click_time`](@ref), [`selection_note`](@ref), [`accepts_selection`](@ref),
[`uses_cursor`](@ref), [`canvas_controls`](@ref), [`available_tools`](@ref).

Canvases are built by [`make_canvas`](@ref) from a plot spec, fresh for every browser session
(invariant 1). Their methods get the [`PlotState`](@ref) of the plot.
"""
abstract type AbstractDomainCanvas end

"""
    mount_canvas!(canvas, fig_slot, plot) -> canvas

Create axes/plots inside `fig_slot` (a `Makie.GridPosition` or `GridLayout`) bound to the
cursor, selection and encoding of `plot::PlotState` and to its session. Register listeners with
`track!(plot, …)`, so they go away with the plot.

A canvas also sets the first encoding, `plot.encoding[] = find_encoding(plot, id)`, and passes clicks on:
`wire_axis_clicks!(pos -> handle_click!(plot, pos), ax, plot)`. It redraws when `plot.cursor`, `plot.selection`,
`plot.encoding`, or `data_version` or `theme` of `plot.session` change.
"""
function mount_canvas! end

"""
    pick_at(canvas, plot, pos) -> AbstractSelection

What a click at data-space position `pos` selects. Default: [`NoSelection`](@ref).
"""
function pick_at end

"""
    click_time(canvas, plot, pos) -> Union{Nothing, Float64}

The time a click points at, for canvases with a time axis: such a click moves the clock.
Default: `nothing`.
"""
click_time(::AbstractDomainCanvas, plot, pos) = nothing

"""
    selection_note(canvas, plot, selection) -> String

What this canvas adds to the readout of a selection, such as the value of the displayed encoding.
"""
selection_note(::AbstractDomainCanvas, plot, selection) = ""

"""
    available_encodings(canvas, adapter) -> Vector{EncodingSpec}
"""
function available_encodings end

"""
    apply_encoding!(canvas, plot, enc::EncodingSpec)

Re-render the canvas for `enc`. Called after `set_encoding!` has populated (or
cleared) the derived channel in the safe order.
"""
function apply_encoding! end

"""
    populate_channel!(canvas, plot, enc::EncodingSpec)

Compute and cache the derived data for a `computed` encoding *before* it becomes active.
Default: no-op.
"""
populate_channel!(::AbstractDomainCanvas, plot, ::EncodingSpec) = nothing

"""
    clear_channel!(canvas, plot, enc::EncodingSpec)

Drop cached data for a `computed` encoding *after* the encoding has switched away.
"""
clear_channel!(::AbstractDomainCanvas, plot, enc::EncodingSpec) = (delete!(plot.channels, enc.id); nothing)

"""
    canvas_controls(canvas, plot, session) -> Vector

Sidebar DOM nodes for the settings of the plot (axes, slice, metric, ...). They are rebuilt when the plot
list changes, so read the current values from the canvas.
"""
canvas_controls(::AbstractDomainCanvas, plot, session) = Any[]

"""
    accepts_selection(canvas, selection) -> Bool

Whether the plot marks this kind of selection. Default: `false`.
"""
accepts_selection(::AbstractDomainCanvas, selection) = false

"""
    uses_cursor(canvas) -> Bool

Whether the plot depends on the time cursor. Default: `true`.
"""
uses_cursor(::AbstractDomainCanvas) = true

"""
    accepts_overlays(canvas) -> Bool

Whether the plot also draws the visible items other than the active one, in their item color. Default: `false`.
"""
accepts_overlays(::AbstractDomainCanvas) = false

"""
    pick_hint(canvas) -> String

Shown in the readout while nothing is selected.
"""
pick_hint(::AbstractDomainCanvas) = PICK_HINT

"""
    canvas_axes(canvas) -> Vector

Makie blocks the canvas owns: theme switches restyle them, and removing the plot deletes them.
"""
canvas_axes(::AbstractDomainCanvas) = Any[]

# ---------------------------------------------------------------------------------------
# Trait 3: diagnostics
# ---------------------------------------------------------------------------------------

"""
    domain_diagnostics(adapter, frame::Integer; entity = nothing) -> Vector{DiagnosticItem}

Diagnostics HUD entries. The default returns `sciml_diagnostics`. Domain plugins
extend this and typically `append!` their own items to `sciml_diagnostics(adapter, frame)`.
"""
function domain_diagnostics end

# ---------------------------------------------------------------------------------------
# Trait 4: symbolic expressions (click tools: core/click_tools.jl)
# ---------------------------------------------------------------------------------------

"""
    compile_symbolic_expr(adapter, expr_str) -> CompiledExpr

Parse `expr_str` with the whitelisted grammar of `SafeExpr` and resolve names against
[`inspectable_symbols`](@ref). Throws a `SafeExprError` with a readable message on
any parse, whitelist, or name-resolution failure.
"""
function compile_symbolic_expr end

# ---------------------------------------------------------------------------------------
# Trait 5: export
# ---------------------------------------------------------------------------------------

"""
    export_item(state, id = active item; plot = true, spec = nothing) -> String
    export_item(io, item, ctx::ExportContext)

Standalone Julia script that recomputes an item. It expects your problem bound to `prob`
(functions are not serialized) and starts with how faithfully it reproduces the run. A live item is
rebuilt from its provenance: its ancestors are solved up to each fork, and the edits made while
steering are replayed at the times they were made. The script then selects the inspected time,
re-evaluates the active expression, and (with `plot = true`) redraws a plot with CairoMakie: `spec`, or
the plot whose settings are open.

Domain packages add a method for their own item type, or [`export_event`](@ref) for their own events.
"""
function export_item end

"""
    export_parameter_patch(state) -> String

A valid Julia expression for the current parameter values: a `NamedTuple` when every name is
an identifier, otherwise a positional vector for `remake(prob; p = ...)`.
"""
function export_parameter_patch end
