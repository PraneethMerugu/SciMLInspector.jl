# Repeated doses

```@setup dose
using CairoMakie, SciMLInspector
shot(v) = static_snapshot(v; theme = :light, size = (1000, 560), formats = (:png,))
```

A drug is taken every 12 hours, absorbed from the gut and cleared from the blood. After three days the clearance falls to a third, for
example because of kidney failure. How far does the drug build up?

```@example dose
using SciMLInspector, OrdinaryDiffEqTsit5, SciMLBase, DiffEqCallbacks
using SymbolicIndexingInterface: SymbolCache

function body!(du, u, p, t)
    absorbed = p[1] * u[1]
    du[1] = -absorbed                       # gut (mg)
    du[2] = absorbed - p[2] / p[3] * u[2]   # blood (mg): clearance (L/h) over volume (L)
    return nothing
end
names = SymbolCache([:gut, :blood], [:absorption, :clearance, :volume], :t)
dose = PeriodicCallback(integrator -> (integrator.u[1] += 100.0), 12.0; initial_affect = true)
prob = ODEProblem(ODEFunction(body!; sys = names), [0.0, 0.0], (0.0, 168.0), [1.0, 4.0, 40.0]; callback = dose)
nothing # hide
```

```@example dose
using SciMLInspector: fork!, steer!
using CommonSolve: step!

function until!(view, t)
    while SciMLInspector.run_times(view.state.adapter)[end] < t
        step!(view.controller, 1)
    end
end
view = inspect(prob, Tsit5(); init_kwargs = (; reltol = 1.0e-8, abstol = 1.0e-8), plots = [TimeseriesSpec(; idxs = ["blood / volume"])])
ctrl = view.controller
until!(view, 72.0)
fork!(ctrl; edits = [:clearance => 4.0 / 3])
until!(view, 168.0)
steer!(ctrl, :A)
until!(view, 168.0)
shot(view)
```

The concentration is in mg/L. The fork goes on with the schedule of the doses, and the run it came from keeps its own.

## A check by hand

In the steady state the mean concentration is the dose rate over the clearance, 100 mg / 12 h / (4 L/h) = 2.08 mg/L. The run without the
change is there after a few half-lives (6.9 h):

```@example dose
script = export_item(view.state, :A; plot = false)
fresh = Module()
Core.eval(fresh, :(prob = $(deepcopy(prob))))
Base.include_string(fresh, script)
sol = Core.eval(fresh, :sol)
ts = range(156, 168; length = 20_001)[1:(end - 1)]
sum(sol(t)[2] for t in ts) / length(ts) / 40
```
