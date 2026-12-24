# A symbolic model

```@setup sym
using CairoMakie, SciMLInspector
shot(v) = static_snapshot(v; theme = :light, size = (1000, 560), formats = (:png,))
```

Models of ModelingToolkit bring names, descriptions and equations with them.

```@example sym
using SciMLInspector, OrdinaryDiffEqTsit5, SciMLBase, ModelingToolkitBase
using ModelingToolkitBase: t_nounits as t, D_nounits as D

@parameters β = 0.4 [description = "infections per contact and day"] γ = 0.1 [description = "recoveries per day"]
@variables S(t) = 0.99 I(t) = 0.01 R(t) = 0.0 Rₑ(t)
@named sir = System([D(S) ~ -β * S * I, D(I) ~ β * S * I - γ * I, D(R) ~ γ * I, Rₑ ~ β * S / γ], t)
model = mtkcompile(sir)
prob = ODEProblem(model, [], (0.0, 100.0))
sol = solve(prob, Tsit5(); reltol = 1.0e-8)
view = inspect(sol; plots = [TimeseriesSpec(; idxs = [:S, :I, :R]), TimeseriesSpec(; idxs = [:Rₑ, "1"])], layout = :stack)
shot(view)
```

`Rₑ`, the number of people that one infected person infects, is not a state but an observed quantity. The epidemic peaks where it falls
below one.

Exported scripts name the parameters, so they stay valid when the order of the parameters changes:

```@example sym
view = inspect(prob, Tsit5())
SciMLInspector.set_parameter!(view.controller, :β, 0.3)
print(export_item(view.state; plot = false))
```
