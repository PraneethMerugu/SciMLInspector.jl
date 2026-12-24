# Steering and forking

```@setup steer
using CairoMakie, SciMLInspector
shot(v) = static_snapshot(v; theme = :light, size = (1000, 560), formats = (:png,))
```

What if the prey had grown faster from some moment on? Start a live run, go to that moment, and continue two versions of it.

```@example steer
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

The buttons of the page are functions as well, so this example can run without a browser.

```@example steer
using SciMLInspector: fork!, steer!, set_parameter!
using CommonSolve: step!

view = inspect(prob, Tsit5(); init_kwargs = (; reltol = 1.0e-8, abstol = 1.0e-8))
ctrl = view.controller
step!(ctrl, 60)                      # item A
fork!(ctrl; edits = [:a => 2.5])     # item B continues from here with another growth rate
step!(ctrl, 80)
steer!(ctrl, :A)
step!(ctrl, 80)
shot(view)
```

Both runs share the time axis. `B` begins where it left `A`.

## Every step is on record

The script of `B` solves `A` up to the fork and goes on from there:

```@example steer
script = export_item(view.state, :B; plot = false)
print(script)
```

The label *Exact* means that the script gives the same run. Here is the check, with the script run in a module of its own:

```@example steer
fresh = Module()
Core.eval(fresh, :(prob = $(deepcopy(prob))))
Base.include_string(fresh, script)
b = view.state.items[2].adapter
again = Core.eval(fresh, :sol)
maximum(maximum(abs, again(t) .- u) for (t, u) in zip(b.ts, b.us))
```
