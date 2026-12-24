# Views and plots

- Layout: the plots are as wide as the page allows, and the controls beside them have their own scrollbar, so both stay in view. `size = (900, 640)` limits the width and sets the least height of the plots; without it, a page of its own is filled to the height of the window. On a narrow page the parameters follow the plots, and a bar at the bottom keeps Play and Step (or the step buttons) and the time in reach. Expression, Model, Diagnostics and Export open on a click; a warning opens the diagnostics.
- Several runs in one plot: a run has the same color in the list, the plots and the legends. A time plot of one run has a color per variable. With two or more runs the color is the run and the line pattern the variable, which the legend explains; the active run has thicker lines. A phase portrait is colored by time, and by run as soon as there are several; choose *Color: time* to keep the time colors.
- `idxs` names what a plot shows, as in SciML's own plots: names, symbolic variables, state numbers, `0` for time, and expressions such as `"x + y"`. A tuple is the axes of a phase portrait (`PhaseSpec(; idxs = (:x, :z))`), a vector several curves against time (`TimeseriesSpec(; idxs = [:x, :y])`).
- Mouse and keyboard: the wheel scrolls the page and zooms with Ctrl held; dragging zooms to a box, and **Fit** shows all data again. A click selects a state within 40 pixels. Tab leaves the plots, every control has a name for screen readers, and the fork dialog closes with Escape.
- Symbol catalog from `SymbolicIndexingInterface` (states, observed, parameters); index fallback for plain problems.
- Safe expression engine (`compile_symbolic_expr`) for derived series, `:expr` encodings, and watch breakpoints. It parses a whitelisted arithmetic/logic subset; arbitrary Julia code is rejected.
- SciML diagnostics: retcode with hints, rejected-step ratio, `f` evaluations, `dt` collapse, NaN/Inf scan, drift of user-supplied invariants (`inspect(sol; invariants = ["x + y"])`).

- Selection: a click selects a state of any visible item, a field site, an ensemble member or condition, or a metric. The readout follows the clock, and a selected site adds its time series to the strip.

- Dark and light themes (WCAG AA contrast checked), responsive layout.

## Plots

- A workspace shows 1 to 4 plots, each with its own type, encoding, settings and click tool: phase portrait, time series, field, kymograph, step size, and the ensemble plots below. Add, change, arrange and remove them in the page; plots that cannot show the run are listed with the reason. A narrow page puts them in one column.
- **Step size** (`StepSizeSpec()`) shows how large every step of the solver was, with events, and for live runs the steps that took several attempts. A solution knows its steps only if it saved all of them, so not with `saveat`; the plot then says so.
- What is drawn is what was solved. A long time curve keeps the smallest and the largest value of every interval, so a fast oscillation fills its band and a single spike stays. A long path through state space leaves out only parts that a later part covers. Maps and jump processes are stairs. Of a run with `save_idxs` only the saved states are listed, under their number in the full state. Complex states show their real part (`Re u[1]`); use `imag(...)` or `abs(...)` in an expression for the rest.
- Plots share the clock and the selection. The clock and target buttons in a plot's header, whose chain shows whether they are linked, give it its own; a time series also shows the series of a selected site unless you turn that off.
- Clicking a plot's header shows its settings in the sidebar. The numbered buttons at an item choose the plots that draw it. A legend that does not fit into the header gets lines of its own above the plot.
- Field plots of a saved run use the color range of the whole run, those of a live run that of the current frame; both can be changed. *Centered on zero* (`diverging = true`) suits fields with both signs.
- The time slider also takes the arrow keys (one frame), Page Up and Page Down (ten) and Home and End.
- The first plot you add in a Julia session takes several seconds to compile; later ones take less than a second.

Dense ODE solutions (no `saveat`) are drawn through the solver's interpolant, so a run with few adaptive steps is not shown as a polyline. Live runs are drawn the same way, with up to 8 points per step, and the curve breaks where a click tool or a callback changed the state. This needs an integrator that can interpolate: one you pass in yourself with `save_everystep = false` also needs `calck = true`, otherwise its steps are straight lines. In both cases frames, the cursor and every reported value stay on the saved points. `saveat` and stochastic solutions are drawn on their saved points. Curves with more points than can be told apart are thinned to the band they fill; zooming into the time plot of a saved run draws the visible times with more of its points. A kymograph of more than 600 frames shows an even selection of them and says so.

## Workspaces

The keywords `plots`, `layout`, `links`, `own`, `items`, `conditions`, `active`, `expression`, `cursor` and `selection` of `inspect` are the fields of [`SciMLInspector.WorkspaceSpec`](@ref); `workspace = spec` takes a whole one. You need not write them by hand: arrange the page, then export it.

- **Export Workspace** (`export_workspace(view)`) writes a script that computes every run of the view and opens them in the current arrangement: plots, layout, links, colors, time, selection and expression. Live runs and their forks become saved solutions over their whole time span. Ensembles are not solved again; the script expects them as `ens`.
- `SciMLInspector.workspace_code(view)` returns only the `inspect(...)` call, for the same input. The title, theme and size are not part of it.
- A reloaded page, a second tab, and a notebook cell that runs again open the way the view was last left, as long as the workspace keywords and the theme in the code are unchanged. **Reset** goes back to what the code asks for. A live run starts over: its forks, edits and time are not kept. The arrangement is kept in memory, so it is gone when the Julia process ends.

## In your own figures

These recipes work with any Makie backend:

```julia
using CairoMakie, SciMLInspector
fig = Figure()
p = phaseportrait!(Axis(fig[1, 1]), sol; idxs = (:x, :y), encoding = :speed)
Colorbar(fig[1, 2], p)
timeseriesplot!(Axis(fig[2, 1]), sol; idxs = [:x, "x + y"])
stepsizeplot!(Axis(fig[3, 1]; yscale = log10), sol)
# a solution whose state is an array: fieldslice!(axis, sol; at = 1.0)
```

## Pictures

- Static output: with CairoMakie loaded, `static_snapshot(view)` returns a `StaticSnapshot` (PNG and SVG) of all plots with their legends for Typst/PDF export and slides, and `save_snapshot("fig.png", view)` writes one. `theme = :light` and `size = (900, 600)` set the look for print without touching the page. Both work with the value of a notebook cell. The live view is deliberately not `showable` as an image, because KaimonSlate ranks `image/png` above `text/html` and would replace the interactive inspector. In the notebook page, `window.__slateSnapshot[cellId]()` returns the latest picture of the live plots (base64 PNG); the view sends it shortly after every change.
