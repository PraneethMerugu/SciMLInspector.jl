# Supporting a new model type

This guide shows how a package adds its own model to the inspector. The example is
[`test/plugin_fixture/CellFixture.jl`](https://github.com/PraneethMerugu/SciMLInspector.jl/blob/main/test/plugin_fixture/CellFixture.jl), a toy cell model: labelled cells on a
lattice that grow, move, divide and die. It has 249 lines, of which about 80 are the model itself, and a test checks
that it uses public names only. Each step works without the later ones.

```julia
using SciMLInspector
const SI = SciMLInspector     # names that are public but not exported: SI.frame_count, ...
```

Add methods only for types your package owns (your run, plot, tool, event or problem type). Every function below has a
docstring with the details.

## 1. Show a saved run

Wrap the run in an adapter and say how many frames it has, at which times, and which quantities can be read.

```julia
struct CellAdapter <: AbstractRunAdapter; run::CellRun; end
SI.frame_count(a::CellAdapter) = length(a.run.t)
SI.run_times(a::CellAdapter) = a.run.t
SI.time_label(::CellAdapter) = "MCS"
SI.inspectable_symbols(::CellAdapter) = [SymbolDescriptor(:cells, count_cells, :observed; label = "number of cells")]
SI.evaluate_symbol(a::CellAdapter, d::SymbolDescriptor, i::Integer; entity = nothing) = d.key(a.run.u[i])
SI.inspect(run::CellRun; kwargs...) = inspect(CellAdapter(run); kwargs...)
```

- `inspect(run)` now opens a time plot with a cursor, expressions such as `cells > 4`, and snapshots.
- Integer times make a step clock (`StepCursor`), other times a time clock.
- The `key` of a `SymbolDescriptor` is yours: only your `evaluate_symbol` reads it. Use the kind `:observed` for computed
  values, `:state` for states and `:parameter` for parameters.
- Several runs on one clock: `inspect(adapter_a, adapter_b)`. They need quantities with the same names.
- `SI.domain_diagnostics(a, i)` adds your own checks to the Diagnostics section.

## 2. Export the run as code

```julia
SI.export_solve(io, ::SI.AbstractItem, a::CellAdapter)     # prints code that ends with `sol = ...`; returns true
SI.export_packages(::SI.AbstractItem, ::CellAdapter) = ["CellFixture"]
SI.run_faithfulness(::CellAdapter) = SI.Faithfulness(SI.Exact)
```

- Export Script and Export Workspace use these. The code may read the problem as `prob`.
- The scripts then read `sol.t`, `sol.u` and `sol[:cells]`, so give your run type these fields and a `getindex`.
- Only say `Exact` when running the code gives the same run. Use `SameDistribution` for a stochastic run without its
  seed. Without these methods the view says "Not reproducible", and a workspace script expects the run itself.

## 3. Let users select your objects

A selection says what was clicked, independent of the plot. Objects that move or vanish are subtypes of
`AbstractEntitySelection`:

```julia
struct CellSelection <: SI.AbstractEntitySelection
    item::Symbol      # which run
    cell::Int
end
```

- `SI.resolve(s, adapter, cursor)` returns a `Resolution` with `:present`, `:absent`, or `:moved` and the new selection.
  In the example, a cell that divided is followed to its first daughter, and a dead cell is absent.
- `SI.selection_summary` is the line in the Selection section.
- `SI.selection_series` is the curve that time plots add for the selection. Put `NaN` where the object does not exist and
  list these rows in `gaps`.
- `SI.retarget(s, item)` is the same object in another run.

Use `SI.frame_at(adapter, cursor)` for the frame (`nothing` outside the run) and `SI.state_at(adapter, i)` for the state.
These also work on live runs.

## 4. Add a plot

A plot has a spec, which is plain data, and a canvas, which holds the Makie objects of one page.

```julia
Base.@kwdef struct LatticeSpec <: AbstractPlotSpec     # every field needs a default
    encoding::Symbol = :volume
end
SI.plot_kinds(::CellAdapter) = Type{<:AbstractPlotSpec}[LatticeSpec, TimeseriesSpec]     # what the menus list
SI.plot_availability(::Type{LatticeSpec}, ::CellAdapter) = SI.available()
SI.make_canvas(spec::LatticeSpec, ::AbstractRunAdapter) = LatticeCanvas(spec, nothing, nothing, nothing)
SI.canvas_spec(::LatticeCanvas, plot::SI.PlotState) = LatticeSpec(; encoding = plot.encoding[].id)
```

`mount_canvas!(canvas, slot, plot)` creates the axis and the listeners. It has to

1. set the first encoding: `plot.encoding[] = SI.find_encoding(plot, canvas.spec.encoding)`;
2. draw the state at `SI.current_frame(plot)`;
3. redraw when `plot.cursor`, `plot.selection`, `plot.encoding` or `plot.session.data_version` change, and restyle
   (`SI.style_axis!`) when `plot.session.theme` does. Register each listener with `SI.track!(plot, on(...))`, so it goes
   away with the plot;
4. pass clicks on: `SI.wire_axis_clicks!(pos -> SI.handle_click!(plot, pos), ax, plot)`.

Then define `available_encodings` (what the colors can show), `apply_encoding!`, `canvas_axes` (needed to remove and
restyle the plot), and `pick_at` (the selection at a clicked position). Optional: `legend_items`, `pick_hint`,
`plot_label`, and `export_plot` for the figure code in exported scripts.

Never share Makie objects or observables between canvases: each page builds its own. Put `SI.outside_note(plot)` in the
title, so the plot says when the run does not cover the time shown.

## 5. Steer a live run

The inspector steers anything that is a `SciMLBase.DEIntegrator`. In the example that is a small struct with the fields
`u`, `p`, `t`, `dt`, `alg` and `sol.prob`, and methods for `init`, `step!`, `derivative_discontinuity!` and `reinit!` (used
by Rewind). With a problem type `<: SciMLBase.AbstractDEProblem`, this opens it:

```julia
inspect(CellProblem(), CellMC(); plots = [LatticeSpec(), TimeseriesSpec()])
```

The adapter of a live run is the built-in `IntegratorAdapter`, with your integrator in its field `integ`. Your plot has to
allow it: `SI.plot_availability(::Type{LatticeSpec}, a::IntegratorAdapter)`.

**A click tool** is a type with a label and an action. The action changes the run with `SI.edit_state!` and returns an
event for the log:

```julia
struct RemoveCellTool <: SI.AbstractClickTool end
SI.tool_label(::RemoveCellTool) = "Remove cell"
SI.available_tools(::LatticeCanvas, ::IntegratorAdapter) = [SI.InspectTool(), RemoveCellTool()]
function SI.apply_tool!(::RemoveCellTool, item::SI.AbstractItem, ::LatticeCanvas, click::SI.Click)
    ...
    return SI.ToolOutcome("Removed cell 5", CellRemoved(t, 5))
end
```

Return `ToolOutcome(why; applied = false)` when nothing was done. The click may come from an older frame than the state
that is changed, so check that the object still exists.

**An event** is a subtype of `AbstractProvenanceEvent` with a field `t`. Without a method of `export_event` the run is
marked "From t = ...", and its exported script starts from the recorded state after the event. With one, scripts replay
the event.

**Forks** use `remake` and `init` of your problem. For other needs, or to refuse a fork with a reason, return your own rule
from `SI.fork_rule_for_problem(::CellProblem)` and add methods of `can_fork`, `plan_fork` or `execute_fork`.

Exported scripts of live runs call `remake(prob; u0, tspan, p)` and `solve(prob, alg)`. When a parameter was edited they
also pass a `DiscreteCallback` and `tstops`, so your `solve` has to apply callbacks, as the example does.

Say whether your model draws random numbers. Until you do, live runs are called "Unverified":

```julia
SI.is_random(::CellProblem) = false
```

With `true`, forks and edited runs are called "Same distribution".

## What does not work yet

All live runs have the same adapter type, so a package cannot change these for its own live runs:

- The clock: it counts in `t`, also when the model counts steps.
- The quantities: for an array state these are the mean, minimum, maximum and norm of the array, and your own quantities are
  missing.
- The "Add plot" menu and the default plots: pass your plots in `plots = [...]`.
- The diagnostics.

## Test your package

- Check that you use public names only: `Base.ispublic(SciMLInspector, name)`. [`test/test_plugin.jl`](https://github.com/PraneethMerugu/SciMLInspector.jl/blob/main/test/test_plugin.jl)
  has a function that finds the names in a file.
- `inspect` works without a browser. `view.state` holds the plots, cursor and selection, so
  `SI.handle_click!(view.state.plots[1], [x, y])` tests a click.
- Run the exported script and compare the result with the run.
- `SI.workspace_code(view)` must open the same view again. If it does not, a field of your spec or selection is not plain
  data.
