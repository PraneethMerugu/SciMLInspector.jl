# A finished run

```@setup saved
using CairoMakie, SciMLInspector
shot(v) = static_snapshot(v; theme = :light, size = (1000, 560), formats = (:png,))
```

Predators `y` eat prey `x`. The names given to the problem are the names in the page.

```@example saved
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

```@example saved
sol = solve(prob, Tsit5(); reltol = 1.0e-8, abstol = 1.0e-8)
view = inspect(sol; plots = [PhaseSpec(; encoding = :speed), TimeseriesSpec(; idxs = [:x, :y, "x + y"])], layout = :main_strip, cursor = 4.0)
shot(view)
```

An expression such as `"x + y"` can be used wherever a name can. In the page, the sliders of the parameters solve the run again.

## Is something conserved?

This model has a conserved quantity. Give it as an invariant, and the diagnostics show how far it drifts:

```@example saved
view = inspect(sol; invariants = ["d*x - c*log(x) + b*y - a*log(y)"])
for d in domain_diagnostics(view.state.adapter, length(sol.t))
    println(rpad(d.label, 16), d.message)
end
```

## Two runs side by side

```@example saved
sol2 = solve(remake(prob; p = [2.0, 1.0, 3.0, 1.0]), Tsit5(); reltol = 1.0e-8, abstol = 1.0e-8)
view = inspect(sol, sol2; items = [ItemSpec(:A; label = "a = 1.5"), ItemSpec(:B; label = "a = 2")], cursor = 5.0)
shot(view)
```

With several runs the color says which run it is, and the line pattern which variable.

## The run as a script

```@example saved
print(export_item(view.state, :B; plot = false))
```

A solution does not store its tolerances, and the script says so. Pass them to have them checked and written down:
`inspect(sol; solve_kwargs = (; reltol = 1.0e-8, abstol = 1.0e-8))`. See [Scripts, and how far to trust them](../manual/scripts.md).
