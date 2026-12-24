"""
    SciMLInspector

Domain-agnostic interactive inspector, live steering workbench, and ensemble explorer for
models that follow the `SciMLBase` / `CommonSolve` / `SymbolicIndexingInterface` interfaces,
rendered with `Bonito` + `WGLMakie`.

Entry point: [`inspect`](@ref). Plugin contract: see `DESIGN.md` §3 and the docstrings of
[`AbstractRunAdapter`](@ref), [`AbstractDomainCanvas`](@ref), [`domain_diagnostics`](@ref),
[`compile_symbolic_expr`](@ref), [`available_tools`](@ref), [`export_item`](@ref), and
[`export_parameter_patch`](@ref).
"""
module SciMLInspector

using Bonito: Bonito, @js_str, DOM
using CommonSolve: CommonSolve
using Logging: Logging
using Makie: Makie
using Observables: Observables, Observable, off, on, onany
using PrecompileTools: PrecompileTools
using Random: RandomDevice, default_rng
using SHA: SHA, sha256
using SciMLBase: SciMLBase
using Serialization: Serialization
using SymbolicIndexingInterface: SymbolicIndexingInterface
using WGLMakie: WGLMakie

const SII = SymbolicIndexingInterface

include("attempt.jl")
include("traits.jl")
include("theme.jl")
include("safe_expr.jl")
include("symbols.jl")
include("core/cursor.jl")
include("solvers/packages.jl")
include("solvers/integrators.jl")
include("solvers/callbacks.jl")
include("solvers/algorithms.jl")
include("solvers/dae.jl")
include("adapters/solution.jl")
include("adapters/integrator.jl")
include("adapters/summary.jl")
include("adapters/ensemble.jl")
include("diagnostics.jl")
include("core/availability.jl")
include("core/faithfulness.jl")
include("core/provenance.jl")
include("core/item.jl")
include("core/quantity.jl")
include("core/selection.jl")
include("core/fork.jl")
include("resolve/stop.jl")
include("resolve/options.jl")
include("resolve/baseline.jl")
include("resolve/edits.jl")
include("resolve/run.jl")
include("resolve/code.jl")
include("resolve/background.jl")
include("core/click_tools.jl")
include("core/idxs.jl")
include("core/plot_spec.jl")
include("core/workspace.jl")
include("state.jl")
include("trial.jl")
include("canvases/common.jl")
include("plotting/frames.jl")
include("plotting/phase.jl")
include("plotting/edit_marks.jl")
include("plotting/timeseries.jl")
include("plotting/field.jl")
include("plotting/steps.jl")
include("plotting/step_plot.jl")
include("canvases/timeseries.jl")
include("canvases/phase_portrait.jl")
include("canvases/step_sizes.jl")
include("canvases/field_slice.jl")
include("canvases/summary.jl")
include("canvases/ensemble/common.jl")
include("canvases/ensemble/parameter_map.jl")
include("canvases/ensemble/distribution.jl")
include("canvases/ensemble/compare.jl")
include("canvases/ensemble/thumbnails.jl")
include("canvases/ensemble/series.jl")
include("plots.jl")
include("live.jl")
include("export/code.jl")
include("export/saved.jl")
include("export/live.jl")
include("export/ensemble.jl")
include("export/workspace.jl")
include("slate_ctx.jl")
include("memo.jl")
include("page/remember.jl")
include("page/cell_page.jl")
include("page/widgets.jl")
include("page/plot_ui.jl")
include("page/solve_panel.jl")
include("page/view.jl")
include("page/clock.jl")
include("page/live_section.jl")
include("page/fork_panel.jl")
include("page/items_section.jl")
include("page/parameters.jl")
include("page/sections.jl")
include("page/page.jl")
include("page/embed.jl")
include("inspect.jl")
include("snapshot.jl")
include("precompile.jl")

export inspect, InspectorView, LiveController
export AbstractRunAdapter, AbstractDomainCanvas
export SolutionAdapter, IntegratorAdapter, SummaryRunAdapter, EnsembleAdapter
export phaseportrait, phaseportrait!, timeseriesplot, timeseriesplot!
export AbstractPlotSpec, PhaseSpec, TimeseriesSpec, FieldSliceSpec, KymographSpec, StepSizeSpec, SummarySpec
export ParameterMapSpec, DistributionSpec, ThumbnailSpec, CompareSpec, ItemSpec
export DiagnosticItem, SymbolDescriptor, EncodingSpec
export domain_diagnostics, compile_symbolic_expr
export export_item, export_parameter_patch, export_workspace
export MemoEnsemble, SlateRegionEnsemble, static_snapshot, save_snapshot

# Names that are not exported. Everything else can change without notice.

# steering a live run and moving through a view from code
public play!, pause!, checkpoint!, rewind!, restart!, fork!, steer!, set_parameter!, set_watch!
public go_to_time!, go_to_frame!, select!, serve
public DAEForkRule, plan_resolve, resolve_run
public register_theme!, available_themes
public DirMemoStore, memo_stats, reset_memo_stats!, emit_progress, StaticSnapshot

# workspaces, and what the code of one can contain
public WorkspaceSpec, workspace_spec, workspace_code, default_workspace
public ShareCursor, ShareSelection, SelectionAsSeries
public AbstractSelection, NoSelection, ItemSelection, StatePoint, SiteSelection, MemberSelection, ConditionSelection, MetricSelection

# a new kind of run (docs/src/extending.md)
public frame_count, run_times, time_label, inspectable_symbols, evaluate_symbol, state_at, default_series, is_random
public AbstractCursor, TimeCursor, StepCursor, frame_at
public AbstractItem, run_adapter
public export_solve, export_packages, export_plot, export_event, run_faithfulness
public Faithfulness, Exact, AssumedOptions, Unverified, SameDistribution, FromTime, NotReproducible

# its objects
public AbstractEntitySelection, Resolution, resolve, retarget, selection_summary, selection_series

# its plots
public plot_kinds, plot_availability, plot_label, make_canvas, canvas_spec, mount_canvas!, canvas_axes, canvas_controls
public Availability, available, unavailable
public PlotState, current_frame, track!, wire_axis_clicks!, handle_click!, style_axis!, outside_note
public available_encodings, find_encoding, apply_encoding!, legend_items
public pick_at, pick_color, pick_hint, click_time, selection_note, accepts_selection, uses_cursor

# its steering
public AbstractClickTool, InspectTool, tool_label, tool_applies, available_tools, apply_tool!, edit_state!, Click, ToolOutcome
public AbstractProvenanceEvent, event_label, event_faithfulness
public AbstractForkRule, NotForkable, ForkPoint, ForkPlan, fork_rule, fork_rule_for_problem, can_fork, plan_fork, execute_fork

end
