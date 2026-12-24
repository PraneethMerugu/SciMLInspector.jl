# SciMLInspector.jl

[![CI](https://github.com/PraneethMerugu/SciMLInspector.jl/actions/workflows/CI.yml/badge.svg)](https://github.com/PraneethMerugu/SciMLInspector.jl/actions/workflows/CI.yml)
[![Docs](https://img.shields.io/badge/docs-dev-blue.svg)](https://praneethmerugu.github.io/SciMLInspector.jl/dev/)

Look into and steer simulations of the [SciML](https://sciml.ai) ecosystem in a web page or a notebook. Built on
[Bonito](https://github.com/SimonDanisch/Bonito.jl) and [WGLMakie](https://docs.makie.org).

![A live run and a fork of it with another parameter](assets/screenshot.png)

- **Look**: phase portraits, time series, fields, step sizes and ensembles on one clock, for one run or several.
- **Steer**: step a solver, change parameters and states, set breakpoints, go back to a checkpoint, and fork a run to try something else.
- **Keep**: every run can be written out as a script. A label says how exactly the script repeats the run.

The numbers are those of a plain `solve`. This is [tested](docs/src/support.md) for about 100 combinations of problem, solver, state and callback.

> [!NOTE]
> The package is new and not registered yet. Names and defaults can still change.

## Installation

Needs Julia 1.12 or newer.

```julia
using Pkg
Pkg.add(url = "https://github.com/PraneethMerugu/SciMLInspector.jl")
```

## Quick start

```julia
using SciMLInspector, OrdinaryDiffEqTsit5, SciMLBase
using SymbolicIndexingInterface: SymbolCache

function lv!(du, u, p, t)
    du[1] = p[1] * u[1] - p[2] * u[1] * u[2]
    du[2] = -p[3] * u[2] + p[4] * u[1] * u[2]
end
names = SymbolCache([:x, :y], [:a, :b, :c, :d], :t)   # optional: without names there are u[1], u[2], p[1], ...
prob = ODEProblem(ODEFunction(lv!; sys = names), [1.0, 1.0], (0.0, 10.0), [1.5, 1.0, 3.0, 1.0])
sol = solve(prob, Tsit5())

inspect(sol)             # a finished run: phase portrait and time series, sliders solve it again
inspect(prob, Tsit5())   # a live run: step, play, breakpoints, checkpoints, forks
```

In a notebook the view appears as the output of the cell. From a script or the REPL, `SciMLInspector.serve(view; port = 8080)` serves it as a page.

Choose the plots yourself with specs (1 to 4 of them, layouts `:single`, `:stack`, `:grid`, `:main_strip`):

```julia
inspect(sol; plots = [PhaseSpec(; encoding = :speed), TimeseriesSpec(; idxs = [:x, "x + y"])], layout = :main_strip)
```

Show several runs of one model on one clock, and say how each is drawn:

```julia
sol2 = solve(remake(prob; p = [2.0, 1.0, 3.0, 1.0]), Tsit5())
inspect(sol, sol2; items = [ItemSpec(:A; label = "baseline"), ItemSpec(:B; label = "a = 2", color = "#d55e00")], cursor = 5.0)
```

## What can be inspected

| Input | View |
| --- | --- |
| `ODESolution`, `RODESolution` (SDE), `(prob, sol)` | Phase portrait (2-D/3-D) or field canvas, synced time series |
| vector/matrix/3-D array states | Field canvas: kymograph, image, or slice, plus aggregate series |
| `(prob, alg)`, `prob`, an integrator | Live steering with `LiveController` |
| two or more solutions as separate arguments | Runs `A`, `B`, ... in the same plots. They need the same states and observed quantities; parameters, times and solvers may differ |
| `NonlinearSolution`, `NamedTuple`, pairs | Scalar summary |
| `EnsembleSolution`, `(ensprob, ens)`, `(probs, ens)`, vector of solutions | Ensemble explorer |

## Documentation

- [Documentation](https://praneethmerugu.github.io/SciMLInspector.jl/dev/) with worked examples
- [What is supported](docs/src/support.md)
- [Supporting a new model type](docs/src/extending.md), for package authors
- [Design notes](DESIGN.md), for contributors
- [Changes](CHANGELOG.md)

## Tests

```sh
julia --project -e 'using Pkg; Pkg.test()'                                    # unit + QA
SCIML_INSPECTOR_TEST_GROUP=browser julia --project -e 'using Pkg; Pkg.test()'  # browser only
```

`SCIML_INSPECTOR_TEST_GROUP=support` compares every kind of run in [`docs/src/support.md`](docs/src/support.md) with a plain `solve`. It takes about half an hour in one process; `SCIML_INSPECTOR_SUPPORT="stiff|delay"` picks groups or cases, so that parts can run side by side.

The browser group needs Node.js, `npm ci` in `test/browser`, and Chrome/Chromium (`CHROME_PATH`, default `/usr/bin/google-chrome`). WebGL runs on SwiftShader, so no GPU is required. Set `SCIML_INSPECTOR_BROWSER=1` to include it in the default run, and `SCIML_INSPECTOR_BROWSER_ONLY=live,fork` to run some sections only.
