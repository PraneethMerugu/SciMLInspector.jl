# SciMLInspector.jl — Architecture & Implementation Design

## 1. Vision & Scope

`SciMLInspector.jl` is a standalone, domain-agnostic interactive simulation workbench for any model obeying `SciMLBase`, `CommonSolve`, and `SymbolicIndexingInterface` (SII), with deep optional extensions for `ModelingToolkit` / `ModelingToolkitBase` and `KaimonSlate.jl`.

It sits in the SciML ecosystem as a sibling to `SymbolicIndexingInterface` and `Makie`:
- `SciMLBase` + `SymbolicIndexingInterface`: inspect solutions, ensembles, integrators, parameters, observed equations, and symbolic expressions uniformly across ODEs, SDEs, DDEs, DAEs, nonlinear/parameter sweeps, and custom spatial/cellular domains.
- `Bonito` + `WGLMakie`: reactive browser UI that renders identically standalone (`inspect(sol)` / `inspect(prob)` / `inspect(ens)`), or as a cell of a **KaimonSlate** or **BonitoBook** notebook. Other hosts are not targeted.
- **Pluggable Domain Architecture**: `SciMLInspector` owns the reusable UI shell, playback, SII expression engine, live integrator steering (`step!` / checkpoint / fork / symbolic watchpoints), ensemble explorer, diagnostics HUD, parameter-patch / script export, and KaimonSlate bindings — while spatial/cellular packages (such as `Potts.jl` / `PottsInspector`) plug in custom canvases, click tools, and domain diagnostics via clean Julia traits without `SciMLInspector` knowing about their internals.

---

## 2. Package Boundaries & Extensions

```
SciMLInspector.jl
├── [deps]
│   ├── Bonito, WGLMakie, Makie, Observables, Logging, PrecompileTools
│   └── SciMLBase, SymbolicIndexingInterface, CommonSolve
├── [weakdeps / extensions]
│   ├── SciMLInspectorMTKExt     (ModelingToolkitBase / Symbolics: equation inspection, structural parameter groups, symbolic sensitivity hints)
│   ├── SciMLInspectorSlateExt   (SlateExtensionsBase: native KaimonSlate widgets, hidden() input binding, theme sync, CAS MemoStore ensemble runner)
│   ├── SciMLInspectorCairoMakieExt (CairoMakie: PNG and SVG snapshots for Typst/PDF and slides)
│   ├── SciMLInspectorDAEExt     (OrdinaryDiffEqNonlinearSolve: algebraic states are solved again after an edit)
│   └── SciMLInspectorJumpProcessesExt (JumpProcesses: the end of a pure jump run, jumps of an integrator made by the user)
```

Strict dependency hygiene:
- **Zero dependency** on domain packages or on `KaimonSlate` itself (`SlateExtensionsBase` is the lightweight extension API).
- Always also support the zero-dep runtime hook `task_local_storage(:slate_ctx)` so host notebooks can inject theme/width/progress context even without loading an extension.

Source folders:

| Folder | What it holds |
| --- | --- |
| `src/solvers/` | Everything that depends on how solvers and callbacks work. `packages.jl` is the only file that knows single packages: extensions add methods to its functions, such as `advance!` or `repair_algorithm`. `integrators.jl` is the only file that looks up fields of integrators beyond `u`, `p`, `t` and `dt`. |
| `src/adapters/` | The run types: saved, live, summary, ensemble. |
| `src/core/` | Plain values: cursor, items, provenance, selections, fork rules, plot specs, workspaces. |
| `src/resolve/`, `src/export/` | Solving a finished run again, and scripts. |
| `src/plotting/`, `src/canvases/` | Makie recipes, and the plots of a view. |
| `src/page/` | The page: one file per section of the sidebar. |

- **Public names** are listed by purpose at the end of `src/SciMLInspector.jl`. Everything else can change without notice.
- **Errors**: a failure that the user should know about is thrown or shown in the page. Where going on without an answer is right, the
  code calls `attempt(f, default, what)`, which logs what went wrong with `JULIA_DEBUG=SciMLInspector`. There is no other silent `catch` in the running program.

---

## 3. Core Architecture & 5 Plugin Traits

Rather than hardcoding one plot type, `SciMLInspector` separates **Data Indexing & Replay**, **Spatial/State Rendering**, **Live Steering**, **Diagnostics**, and **Script Export** behind 5 pluggable trait interfaces:

### Trait 1: `AbstractRunAdapter`
Normalizes any inspectable object (`ODESolution`, `SDESolution`, `EnsembleSolution`, `DEIntegrator`, `(prob, sol)`, or custom domain wrapper):
- `frame_count(adapter)::Int`
- `run_times(adapter)::AbstractVector` (numeric simulation time `t` or step index `MCS`, plus time-axis label e.g. `"t"` vs `"MCS"`)
- `inspectable_symbols(adapter)` -> catalog of SII state symbols, parameters (`tunable` vs fixed), observed variables, and domain fields
- `evaluate_symbol(adapter, sym_or_expr, frame_idx; entity=nothing)` -> scalar or per-entity vector via SII `getsym` / `observed`
- `default_series(adapter)` -> sensible initial timeseries selection (never raw uninformative `StateIndex`)
- `plot_kinds(adapter)` -> the plot types offered for this kind of run, and `default_workspace(adapter)` -> the plots, layout and links it opens with

### Trait 2: `AbstractPlotSpec` and `AbstractDomainCanvas`
A workspace shows 1 to 4 plots. A **spec** is plain data that says what a plot shows (`PhaseSpec(; idxs = (:x, :y))`) and prints as Julia code; `make_canvas(spec, adapter)` turns it into a mounted **canvas**, and `canvas_spec(canvas, plot)` reads the current settings back. Each mounted plot has a `PlotState` with its own encoding, channels, click tool, links, cursor and selection.
- `plot_availability(SpecType, adapter)` -> whether the plot can show this run, with the reason when it cannot
- Built-in ensemble plots: `ParameterMapSpec`, `DistributionSpec`, `CompareSpec`, `ThumbnailSpec`, and `TimeseriesSpec` for the members over time. Other built-in canvases:
  - `PhasePortraitCanvas` (2D or 3D state-space phase portrait + vector field / nullclines when available for 2D ODEs, click-to-select trajectory point / initial condition)
  - `TimeseriesCanvas` (multi-state trajectory overview + brush/scrub cursor when no spatial/phase axes apply)
  - `FieldSliceCanvas` (generic 2D/3D array/heatmap slice with axis/slice selector + colormap range mode: auto vs fixed-t0)
  - Domain plugins (e.g., `PottsCanvas` for hex/square/3D cellular Potts lattices) define their own spec and canvas subtypes and list the spec in `plot_kinds`
- `mount_canvas!(canvas, fig_slot, plot)`
- `pick_at(canvas, plot, pos)` -> returns a typed selection (`StatePoint`, `SiteSelection`, `MemberSelection`, ... or a plugin's `AbstractEntitySelection`); `click_time` for canvases with a time axis; `selection_note` for what the canvas adds to the readout
- `available_encodings(canvas, adapter)` & `apply_encoding!(canvas, plot, encoding)`
- Links between plots are types: `ShareCursor`, `ShareSelection`, `SelectionAsSeries`. `uses_cursor(canvas)` and `accepts_selection(canvas, selection)` say what a plot reacts to; `translate_selection` changes a shared selection for one plot.

**Workspaces.** `WorkspaceSpec` is everything a user can arrange, as plain data: plots, layout, links, items, clock, selection and expression. `inspect` takes its fields as keywords, `workspace_spec(state)` reads it back from a session, `workspace_code` prints the call, and `export_workspace` adds the code that computes the runs. A spec round-trips: opening the printed call gives the same spec. `reset_plots!` goes back to what the code asked for.

### Trait 3: `domain_diagnostics(adapter, frame_idx; entity=nothing) -> Vector{DiagnosticItem}`
Standardized diagnostics badge/HUD strip inside the dashboard:
- Built-in SciML checks (via `SciMLBase.successful_retcode`, `sol.stats`, `sol.destats`):
  - non-success `retcode` warnings (`DtLessThanMin`, `MaxIters`, `Unstable`)
  - step rejection ratio (`nreject / (naccept + nreject)`), stiffness/dt collapse detection
  - NaN/Inf scan, conservation/invariant drift when observed invariants exist
- Domain plugins append domain-specific `DiagnosticItem`s (e.g. cellular energy, cell count, chemotactic gradient bounds).

### Trait 4: `compile_symbolic_expr(adapter, expr_str)` & `available_tools(canvas, adapter)`
- Safe SII-backed expression evaluator (whitelisted math `+ - * / ^ sqrt exp log abs sin cos tanh ifelse < > <= >= == != && ||`, resolving SII state/observed/parameter names and entity attributes; raises clean structured error strings, never crashes UI).
- Supports BOTH:
  - **Live Watchpoints** in `LiveController`: halt `Step` / `Play` deterministically when an SII/domain condition becomes true, highlight the triggering entity/time, and surface clear `"Breakpoint @ t=...: <expr>"` feedback.
  - **Computed Color Encodings / Derived Series**: live evaluation across frames/entities.
- `available_tools(canvas, adapter)` lists click tools, which are types (`InspectTool`, `PerturbStateTool`, `SetInitialConditionTool`, `PulseSiteTool`; domain plugins add e.g. an `AblateCellTool`). `tool_applies` gives the reason when a tool cannot act; `apply_tool!` returns the provenance events that `LiveController` logs.

### Trait 5: `export_item(state)` & `export_parameter_patch(state)`
Produces **copy-ready, standalone, syntactically valid Julia code** (validated with `Meta.lower` in tests!):
- Emits valid `NamedTuple` parameter patches (`(; p1 = ..., p2 = ...)`) cleanly skipping indexed/vector parameter syntax that cannot appear as bare NamedTuple keys unless formatted as `remake(prob; p = [...])` with SII `setp` / `remake`.
- `export_solve(io, item, adapter)` prints the code that computes one run; `export_workspace` calls it for every run of a view.
- Includes copy-to-clipboard button + clean `<pre>` reveal / scroll-into-view.

---

## 4. Built-in Dashboards & Modes

### A. Solution / Trajectory Explorer (`inspect(sol)` / `inspect(prob, sol)`)
- Phase portrait (2D/3D) or spatial/field canvas + synchronized SII timeseries with draggable time cursor `t`.
- Interactive parameter / initial-condition display, hover/click inspection card, live symbolic expression evaluator (`Eval Expr`), and dark/light theme support.

- Solving again with other values (`src/resolve/`). `ResolveSettings` in the `SolutionAdapter` holds what the caller said about the original `solve`; `baseline_check` compares a solve of the unchanged problem with the run and keeps the result there, for all sessions of a view. `plan_resolve` validates, `resolve_run` solves, `Resolver` does it in the background:
  - One solve at a time, on another thread. Only the newest request waits; a running solve that became outdated may finish within `patience`. A `DiscreteCallback` that reads a `StopSignal` ends it and gives way every few milliseconds, so the page answers with a single Julia thread, too.
  - Results and observables arrive on the task of the thread that made the request, while `resolver.lock` is held.
  - Every solve gets a `deepcopy` of a pristine problem together with the keywords, so that a callback and the model go on sharing data. The `FunctionWrapper`s of a solved problem are taken off first, because their copies call the original function.
  - Options that the check accepts stay *assumed*: an option without effect in the original run cannot be seen in it, so edited runs are `AssumedOptions`, not `Exact`. Given options are checked, too, but a mismatch only warns. Even steps are tried as adaptive, fixed and `tstops`; the one that called the model as often as the run did is taken.
  - Edits are always relative to the original run, also for a run that was solved again. `ResolvedSource` records them; the export is one `remake` and one `solve`.
- Solver steps (`step_sizes`, `src/plotting/steps.jl`): accepted steps and events, or the reason why they are not known. Solvers only count rejected attempts; live runs read the count after every step and so know where they were.

### B. Live Interactive Steering (`inspect(prob)` / `inspect(integrator)`)
- Wraps `CommonSolve.init(prob, alg; ...)` in a `LiveController` supporting:
  - `Step` (configurable stride, validated positive), `Play / Pause` (with explicit green `● RUNNING` / amber `⏸ PAUSED` pill and `requestAnimationFrame` backpressure).
  - Live `setp` / `reinit!` / `set_u!` tunable parameter sliders + synced numeric inputs (`Observables` bound cleanly without feedback loops).
  - Symbolic `Watch:` breakpoint expressions (with syntax validation badge `"Watching: ..."` vs clean parse error).
  - Interactive **Checkpoint** & **Fork** (item A vs item B, each with its provenance) preserving snapshots so users can rewind, alter parameters or click-perturb state, and compare trajectories side-by-side. Each item keeps its own checkpoint; Rewind acts on the steered item, and a fork starts from the current state unless a checkpoint is chosen.
  - Live curves: every recorded step keeps 9 points of the solver's interpolant (`StepCurve`), used only for drawing. Where the state changes without motion (click tools, callbacks) the curve breaks.
  - Live diagnostic stats HUD (e.g., `t`, `dt`, `naccept/nreject` since last step/intervention, custom diagnostics).

### C. Ensemble & Parameter-Sweep Explorer (`inspect(ens)` / `inspect(probs, ens_sol)`)
Designed from first principles for parameter space exploration without overwhelming the user:
The views below are separate plots that share the selection, so any four of them can be shown at once. Conditions and members are listed in the sidebar, where members can be pinned; time plots draw a condition as members, as its mean, or not at all (means by default above 50 members).
1. **Parameter map**: 2D parameter/metric scatter with discrete condition means, continuous colorbars, interactive click-to-select active condition/replica.
2. **Compare**: side-by-side state/phase comparison of the selected member with the previous selection or a pinned member (`B (#j) vs A (#i) · Δmetric=...`).
3. **Distribution**: per-condition scatter + condition-mean diamond overlays across parameter combinations (with clean non-overlapping tick formatting!).
4. **Thumbnails**: crisp miniature previews per condition with gold active border and condition labels.
5. **Scalar Summary fallback (`SummaryRunAdapter`)**: automatically hides frame sliders, spatial controls, and empty time axes when ensemble trajectories reduce to scalar summary metrics (one plot fills the figure; plots that need trajectories are offered with the reason why they do not apply).

---

## 5. KaimonSlate-First Integration (`SciMLInspectorSlateExt`)

When running inside `KaimonSlate.jl` (checked cleanly via `task_local_storage(:slate_ctx)` and `SlateExtensionsBase`):
1. **Theme & Layout Sync (`slate_theme`)**: reads `SLATE_PALETTES` (`dark` / `light` background, surface, foreground, accent, danger colors) and host column width so dashboards feel visually native in Slate notebooks.
2. **Bidirectional `hidden()` / `bind_observable` Integration**: tunable parameter widgets (`T`, `k`, `V0`, etc.) can bind directly to Slate notebook `hidden` reactive variables — sliding a parameter in the dashboard updates downstream Slate cells in-place, and programmatic Julia updates in the notebook move the inspector slider cleanly.
3. **Publication Dual-MIME `Base.show` (`CairoMakie` / static fallback)**:
   - Interactive `text/html` for live browser/Slate execution. In a cell this is an iframe (`src/page/cell_page.jl`), see invariant 7.
   - Clean static `image/png` / `image/svg+xml` snapshot for `KaimonSlate.export_typst` PDF compilation and `slide_figure` presentations.
   - `window.__slateSnapshot` JS hook for automated visual capture in Slate. Slate calls it synchronously, so the page of the view sends its picture ahead of time.
4. **Non-blocking `ProgressLogging` Telemetry**: long ensemble runs / live sweeps report progress natively to Slate's progress bar.
5. **Milestone 2+: `SlateRegionEnsemble()` (`EnsembleAlgorithm`)**: executes `EnsembleProblem` sweeps directly through KaimonSlate's content-addressed `MemoStore` / `region_sweeps` so parameter grids survive restarts, skip redundant re-runs, and hydrate straight into `inspect(ens)`!

---

## 6. Hard-Won Engineering Invariants (MUST ENFORCE FROM DAY 1)

These invariants were discovered and battle-tested through multi-session Playwright Chromium WebGL audits of an earlier inspector. Violating them causes silent UI freezes, stale cross-session state, or layout overflow:

1. **Per-Session State & `Figure` Isolation (`parts0` + `build_fn()`)**
   - NEVER share a single `Makie.Figure`, `Axis`, or mutable UI `Observable` graph across HTTP/WebSocket browser requests!
   - Every browser session (`Bonito.App() do session ... end`) must instantiate its own `SessionState` and its own `Figure`.
   - What sessions do share is the last arrangement, as a plain `WorkspaceSpec` (`src/page/remember.jl`): a new session starts from it, and nothing is synchronized between open pages. In a notebook it is kept per notebook, cell and view.
   - All plots of a session share one `Figure`, because browsers allow only about 16 WebGL contexts per page. The plot headers are page elements laid over it; the page's grid and the figure's layout use the same padding, gap and row shares.
   - Makie blocks may only be created or deleted while no page is still receiving the scene (`run_ui_task!` waits for that).
   - `session.on_close` must ONLY clean up ephemeral per-session controllers/copies (e.g. a cloned live integrator), NEVER destroy shared trajectory/ensemble input data so reloads and multiple tabs always render fresh canvases.
2. **Makie `ComputePipeline` Type Stability (`RenderFrameBox`)**
   - Wrap dynamic plot data (`Matrix`, `Vector`, state snapshots) inside a concrete mutable/immutable struct (e.g. `RenderFrameBox{T}` or concrete `RenderFrame`), never raw `Observable{Any}` inside `ComputePipeline` `TypedEdge`s.
3. **Safe Order of Mutation in `set_encoding!`** (per plot: each `PlotState` has its own encoding and channels)
   - When switching *away* from a custom computed channel encoding: update `plot.encoding[] = new_enc` **FIRST**, before clearing or mutating derived channel caches (otherwise intermediate `lift`/`on` listeners re-read missing keys).
   - When switching *to* a computed channel encoding: populate the derived channel data **FIRST**, then flip `plot.encoding[]`.
4. **Type-Polymorphic `Observable{Any}` Plot Attributes**
   - Attributes like `Colorbar.ticks`, `Axis.xticks`, and `Colorbar.colorrange` that switch between numeric ranges (`(0.0, 1.0)`) and categorical label vectors (`([1, 2], ["A", "B"])`) MUST use `Observable{Any}` (explicitly typed at creation; never via `lift(...)` whose first return type locks the `Observable`'s type parameter).
5. **Integer-Only `ack_tick` Over `Bonito.onjs` / MsgPack**
   - Never capture complex Julia structs inside `js"..."` or send non-MsgPack-serializable structs across WebSockets. Keep frames/adapters server-side; drive client animation backpressure with a plain `Observable{Int}` `ack_tick` synced via `requestAnimationFrame`.
6. **Bonito Widget Styling & Layout Overflow Discipline**
   - Always pass `Bonito.Styles(...)` (or `Bonito.CSS(...)`) to `Bonito.Button`, `Dropdown`, `Slider`, etc. — NEVER plain `String`s (`Bonito.Button` throws `MethodError` on `String` styles).
   - Use CSS custom properties (`--si-bg`, `--si-surface`, `--si-fg`, etc.) + dark/light contrast verification (>= 4.5:1 for text & error messages).
   - All sidebar dropdowns use `width:100%;max-width:100%;box-sizing:border-box;text-overflow:ellipsis;overflow:hidden`; action buttons use `white-space:nowrap`.
   - Separate multi-column Makie panels with generous `colgap!(fig.layout, 28)` so neighbor colorbars never collide with `Axis.ylabel`. When a secondary timeseries row exists below a 2-column grid, span `fig[2, 1:2]` cleanly.
   - Serve/silence `/favicon.ico` cleanly (or include an inline data URI `<link rel="icon">`) so headless browser audits achieve **strictly zero console errors**.
7. **A View in a Notebook Cell Has Its Own Page**
   - WGLMakie numbers the scenes of a page and draws them strictly in order, but every new cell output starts at 1. A view placed directly in the notebook page is therefore blank after its cell runs again. An iframe gives each run a fresh page, without touching WGLMakie's internals.
   - The address is fixed per notebook, cell and view; the run id in it is random. A request for an earlier run gets a notice, never the data of another run.
   - The cell is declared `volatile`. KaimonSlate would otherwise store the output of a slow cell and show it later without running the cell.
   - This holds for KaimonSlate, which inserts HTML. BonitoBook and Bonito apps have one session for the whole page, so the scene numbers go on and `Bonito.jsrender` puts the view directly into the page (`src/page/embed.jl`).
8. **A View Is Not Alone in Its Page**
   - Scripts look for elements inside their own `.si-root`, never in the whole document, and leave the page's icon alone.
   - Bonito closes the session of a replaced output only when the next one is replaced. Until then the session is marked `CLOSED`, which a running live view checks at every update.

---

## 7. Prior Art

The patterns for the page, for live steering and for ensembles come from an earlier inspector for cellular Potts models. The rules for
notebook hosts follow [KaimonSlate](https://github.com/kahliburke/KaimonSlate.jl).

---

## 8. Concepts

"Open" means that plugins may add subtypes or methods, "closed" a fixed set. [`docs/src/extending.md`](docs/src/extending.md)
shows the open ones with an example.

| Concept | Types and key functions | |
|---|---|---|
| Cursor | `NoCursor`, `TimeCursor(t, follow_live)`, `StepCursor(k)`; `time_domain`, `interpolation_kind`, `frame_at`, `cursor_at` | closed |
| Items | `AbstractItem`: `SolutionItem`, `LiveBranchItem`, `MemberItem`, `PinnedItem` | open |
| Groups | `AbstractItemGroup`: `EnsembleItemGroup`, `ConditionItemGroup`; children are built on demand | open |
| Appearance | `ItemAppearance(; color, visible, plots)`, in code `ItemSpec` | closed |
| Provenance | `Provenance(source, start, events)`: where a run came from and every edit since | open |
| Faithfulness | `Exact`, `AssumedOptions`, `Unverified`, `SameDistribution`, `FromTime`, `NotReproducible`; `combine` keeps the worst | closed |
| Export | `export_item`, `export_solve`, `export_event`; an event without a method makes the export valid only from that event on | open |
| Fork rules | `AbstractForkRule`: `can_fork`, `plan_fork` (changes nothing), `execute_fork` | open |
| Selections | `AbstractSelection`, returned by `pick_at`; plugins subtype `AbstractEntitySelection` | open |
| Click tools | `AbstractClickTool`: `tool_applies`, `apply_tool!` | open |
| Plots | `AbstractPlotSpec` (plain data that prints as Julia code) and the mounted `AbstractDomainCanvas` | open |
| Links | `ShareCursor`, `ShareSelection`, `SelectionAsSeries` | open |
| Persistence | `WorkspaceSpec`, `workspace_code`, `export_workspace` | closed |

The shared cursor is a time and not a frame index, because the runs of a view have different grids: forks start late, stochastic
steps adapt, ensembles are resampled.

Rules for new hooks:

1. Dispatch on types that the plugin owns (adapter, item, spec) first; the problem type is only the built-in fallback.
2. Specs name quantities by `Symbol` or expression string, so that they print as valid Julia.
3. Every hook has a fallback and can be asked first (`Availability(ok, reason)`), so the page switches things off with a reason
   instead of raising an error.

## 9. Decisions

- One clock per workspace. Coupled models with two clocks are out of scope.
- One to four plots, in the layouts `:single`, `:stack`, `:grid` and `:main_strip`. This bounds the cost of drawing.
- Groups with more than 50 members start with their means.
- Plots are found through `plot_kinds(adapter)`. There is no registry.
- Edited, rewound and forked stochastic runs are *Same distribution*, because replaying their noise is not verified in general.
- An edited run that was solved with assumed options is *Assumed options* and never *Exact*: an option that made no difference in the
  original run cannot be seen in it.
- Edits of a finished run are always relative to the original run, so going back to the old values gives the old run.
- With two or more runs in a time plot, color means run and line pattern means variable.
- Rewind and Restart build a new integrator. `reinit!` runs the initial equations of ModelingToolkit models again, keeps the
  old start time, keeps resized caches, and gave restarted adaptive SDE runs a wrong variance (a defect of the solver).
- An edit of a DAE keeps the differential states and solves the algebraic ones again with an algorithm that works from the current
  state. The initialization of a ModelingToolkit model is not used for this: it would put the run back to its initial values.
- A restart of a run at a later time does not set its callbacks up again. Their data and their schedules, which DiffEqCallbacks
  keeps in task-local storage, belong to the run: every run has its own storage, and every fork a copy.
- A run that starts at an event is told so through fields of the integrator that are not public (`_set_event!`), and so is its
  script: solvers have no public way, and `reinit!` only keeps the event of an integrator that is still at it. Where a solver lacks
  the fields, the run is not *Exact*. There is a public replacement: wrap the condition of the callback that fired, so that its first
  check is made `repeat_nudge` of a step later, as solvers do after their own events. `test/test_event_start.jl` checks that both
  give the same numbers. It is not used, because it does not say which callback fired, and the callbacks of the user would have to
  be exchanged at every start.
- A script of a fork whose callbacks keep data solves the whole run from its beginning.
- Correct or refused: a kind of run that would give other numbers than `solve` is refused with the reason. `test/test_support.jl`
  checks this for every row of `docs/src/support.md`.

**Loading time.** `src/precompile.jl` opens, draws and steers views of a made-up model while the package is built. It has to draw
*changes* as well: Makie compiles the update of a plot at its first change, not when the plot is first drawn. Types that hold the
problem or the solver are kept out of the page code (`ViewOptions`, `RunMaker`), and calls into solvers go through `solver_call`
(an `invokelatest`), because loading a solver adds methods to `init` and `solve` and would throw away compiled code that led there.

**Size of the plots.** Plots are drawn after the page has reported its size. Makie sends the new place of the data at once but
that of axes with the next update of the server, so a resize after the first picture shows both apart for a moment. This still
happens while a window is being resized.
