# SciMLInspector.jl

Look into and steer simulations of the [SciML](https://sciml.ai) ecosystem in a web page or a notebook.

![A live run and a fork of it with another parameter](assets/screenshot.png)

## Installation

SciMLInspector needs Julia 1.12 or newer. It is not registered yet:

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

In a notebook the view appears as the output of the cell. From a script or the REPL,
`SciMLInspector.serve(view; port = 8080)` serves it as a page.

## What can be inspected

| Input | View |
| --- | --- |
| `ODESolution`, `RODESolution` (SDE), `(prob, sol)` | Phase portrait (2-D/3-D) or field canvas, synced time series |
| vector/matrix/3-D array states | Field canvas: kymograph, image, or slice, plus aggregate series |
| `(prob, alg)`, `prob`, an integrator | Live steering with `LiveController` |
| two or more solutions as separate arguments | Runs `A`, `B`, ... in the same plots. They need the same states and observed quantities; parameters, times and solvers may differ |
| `NonlinearSolution`, `NamedTuple`, pairs | Scalar summary |
| `EnsembleSolution`, `(ensprob, ens)`, `(probs, ens)`, vector of solutions | Ensemble explorer |

[What is supported](support.md) lists what is tested against plain solves.

## Where to go next

- **Examples** with code that was run for this page: [A finished run](examples/saved.md), [Steering and forking](examples/steering.md),
  [Repeated doses](examples/doses.md), [A field](examples/field.md), [A parameter sweep](examples/sweep.md) and
  [A symbolic model](examples/symbolic.md).
- **Manual**: [plots and workspaces](manual/views.md), [live runs](manual/steering.md), [solving again](manual/resolve.md),
  [scripts](manual/scripts.md), [notebooks](manual/notebooks.md).
- [Supporting a new model type](extending.md) in your own package.

The pictures in the examples are made with `static_snapshot`. In a notebook or a browser the same views are interactive.
