# A field

```@setup field
using CairoMakie, SciMLInspector
shot(v) = static_snapshot(v; theme = :light, size = (1000, 560), formats = (:png,))
```

A population spreads over a plane: logistic growth and diffusion, the Fisher-KPP equation, on a grid with periodic edges.

```@example field
using SciMLInspector, OrdinaryDiffEqTsit5, SciMLBase

function spread!(du, u, p, t)
    D, r = p
    n, m = size(u)
    for j in 1:m, i in 1:n
        around = u[mod1(i - 1, n), j] + u[mod1(i + 1, n), j] + u[i, mod1(j - 1, m)] + u[i, mod1(j + 1, m)]
        du[i, j] = D * (around - 4u[i, j]) + r * u[i, j] * (1 - u[i, j])
    end
    return nothing
end
u0 = [exp(-((i - 20)^2 + (j - 32)^2) / 8) for i in 1:64, j in 1:64]
prob = ODEProblem(spread!, u0, (0.0, 16.0), [1.0, 1.0])
sol = solve(prob, Tsit5(); saveat = 0.25)
view = inspect(sol; plots = [FieldSliceSpec(), FieldSliceSpec(; encoding = :gradient), TimeseriesSpec(; idxs = [:u_mean])], cursor = 8.0)
shot(view)
```

The state is a matrix, so it is drawn as a field, with its mean against time. In the page, a click on a site adds the
time series of that site.
