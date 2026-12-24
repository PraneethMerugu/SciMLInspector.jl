# A parameter sweep

```@setup sweep
using CairoMakie, SciMLInspector
shot(v) = static_snapshot(v; theme = :light, size = (1000, 560), formats = (:png,))
```

```@example sweep
using SciMLInspector, OrdinaryDiffEqTsit5, SciMLBase
using SymbolicIndexingInterface: SymbolCache

function lv!(du, u, p, t)
    du[1] = p[1] * u[1] - p[2] * u[1] * u[2]
    du[2] = -p[3] * u[2] + p[4] * u[1] * u[2]
    return nothing
end
names = SymbolCache([:x, :y], [:a, :b, :c, :d], :t)
prob = ODEProblem(ODEFunction(lv!; sys = names), [1.0, 1.0], (0.0, 10.0), [1.5, 1.0, 3.0, 1.0])
nothing # hide
```

Solve the model for a grid of two parameters. The inspector finds out what was varied.

```@example sweep
grid = [(a, d) for a in range(1.0, 2.5; length = 6) for d in range(0.6, 1.4; length = 5)]
sweep = EnsembleProblem(prob; prob_func = (prob, ctx) -> remake(prob; p = [grid[ctx.sim_id][1], 1.0, 3.0, grid[ctx.sim_id][2]]))
ens = solve(sweep, Tsit5(), EnsembleSerial(); trajectories = length(grid), saveat = 0.05)
view = inspect(sweep, ens; plots = [ParameterMapSpec(; metric = "x", reduce = :max), CompareSpec(), TimeseriesSpec(; idxs = [:x])])
shot(view)
```

The map shows the largest number of prey for every pair of parameters. A metric is any name or expression. A click on the map selects a
run in all plots.
