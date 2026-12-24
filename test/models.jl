# Shared test models. Included once per test process.

module TestModels
export pl, cv

using SciMLBase: SciMLBase, ODEFunction, ODEProblem, SDEFunction, SDEProblem, solve, remake,
    EnsembleProblem, EnsembleSerial
using SymbolicIndexingInterface: SymbolCache
using OrdinaryDiffEqTsit5: Tsit5
using StochasticDiffEq: SOSRI

function lv!(du, u, p, t)
    a, b, c, d = p
    du[1] = a * u[1] - b * u[1] * u[2]
    du[2] = -c * u[2] + d * u[1] * u[2]
    return nothing
end

function lv_nt!(du, u, p, t)
    du[1] = p.a * u[1] - p.b * u[1] * u[2]
    du[2] = -p.c * u[2] + p.d * u[1] * u[2]
    return nothing
end

function lorenz!(du, u, p, t)
    σ, ρ, β = p
    du[1] = σ * (u[2] - u[1])
    du[2] = u[1] * (ρ - u[3]) - u[2]
    du[3] = u[1] * u[2] - β * u[3]
    return nothing
end

function heat1!(du, u, p, t)
    n = length(u)
    for i in 1:n
        du[i] = p[1] * (u[mod1(i + 1, n)] + u[mod1(i - 1, n)] - 2u[i])
    end
    return nothing
end

function heat2!(du, u, p, t)
    n, m = size(u)
    for j in 1:m, i in 1:n
        du[i, j] = p[1] * (u[mod1(i + 1, n), j] + u[mod1(i - 1, n), j] + u[i, mod1(j + 1, m)] + u[i, mod1(j - 1, m)] - 4u[i, j])
    end
    return nothing
end

decay3!(du, u, p, t) = (du .= -p[1] .* u; nothing)
noise!(du, u, p, t) = (du .= 0.1 .* u; nothing)
oscillator!(du, u, p, t) = (du[1] = u[2]; du[2] = -p[1] * u[1]; nothing)

const LV_SYS = SymbolCache([:x, :y], [:a, :b, :c, :d], :t)
const LV_P = [1.5, 1.0, 3.0, 1.0]

lv_prob(; tspan = (0.0, 10.0)) = ODEProblem(ODEFunction(lv!; sys = LV_SYS), [1.0, 1.0], tspan, copy(LV_P))
lv_plain_prob() = ODEProblem(lv!, [1.0, 1.0], (0.0, 10.0), copy(LV_P))
lv_nt_prob() = ODEProblem(lv_nt!, [1.0, 1.0], (0.0, 10.0), (a = 1.5, b = 1.0, c = 3.0, d = 1.0))
lorenz_prob() = ODEProblem(
    ODEFunction(lorenz!; sys = SymbolCache([:x, :y, :z], [:σ, :ρ, :β], :t)),
    [1.0, 0.0, 0.0], (0.0, 20.0), [10.0, 28.0, 8 / 3]
)
heat1_prob() = ODEProblem(heat1!, [exp(-((i - 32) / 5)^2) for i in 1:64], (0.0, 5.0), [0.5])
heat2_prob() = ODEProblem(heat2!, [sin(i / 3) * cos(j / 4) for i in 1:24, j in 1:20], (0.0, 2.0), [0.2])
heat3_prob() = ODEProblem(decay3!, [sin(i) * cos(j) + k / 10 for i in 1:8, j in 1:9, k in 1:10], (0.0, 1.0), [0.3])
sde_prob() = SDEProblem(SDEFunction(lv!, noise!; sys = LV_SYS), [1.0, 1.0], (0.0, 5.0), copy(LV_P))
oscillator_prob() = ODEProblem(
    ODEFunction(oscillator!; sys = SymbolCache([:q, :v], [:k], :t)), [1.0, 0.0], (0.0, 10.0), [4.0]
)

lv_sol() = solve(lv_prob(), Tsit5())
lorenz_sol() = solve(lorenz_prob(), Tsit5())
heat1_sol() = solve(heat1_prob(), Tsit5(); saveat = 0.1)
heat2_sol() = solve(heat2_prob(), Tsit5(); saveat = 0.2)
heat3_sol() = solve(heat3_prob(), Tsit5(); saveat = 0.25)
sde_sol() = solve(sde_prob(), SOSRI(); seed = 1)

# --- ensembles ---------------------------------------------------------------------------

# 4 × 3 grid over (a, d); deterministic ODE, one member per condition
const SWEEP_A = [1.0, 1.25, 1.5, 1.75]
const SWEEP_D = [0.5, 1.0, 1.5]
function lv_sweep_prob_func(prob, ctx)
    i = ctx.sim_id
    p = copy(prob.p)
    p[1] = SWEEP_A[mod1(i, 4)]
    p[4] = SWEEP_D[cld(i, 4)]
    return remake(prob; p)
end
lv_sweep_ensprob() = EnsembleProblem(lv_prob(); prob_func = lv_sweep_prob_func)
lv_sweep_ens() = solve(lv_sweep_ensprob(), Tsit5(), EnsembleSerial(); trajectories = 12, saveat = 0.1)
# adaptive saving (members saved at different times) to exercise grid resampling
lv_sweep_ens_adaptive() = solve(lv_sweep_ensprob(), Tsit5(), EnsembleSerial(); trajectories = 12)

# SDE: 3 values of `a` × 4 noise replicates
function sde_rep_prob_func(prob, ctx)
    i = ctx.sim_id
    p = copy(prob.p)
    p[1] = [1.0, 1.5, 2.0][cld(i, 4)]
    return remake(prob; p, seed = UInt64(i))
end
sde_rep_ens() = solve(EnsembleProblem(sde_prob(); prob_func = sde_rep_prob_func), SOSRI(), EnsembleSerial(); trajectories = 12, saveat = 0.05)

# scalar-summary ensemble: output_func reduces each run to metrics
function summary_output(sol, ctx)
    xs = sol[:x]
    return ((; x_max = maximum(xs), x_final = xs[end], ok = Float64(SciMLBase.successful_retcode(sol.retcode))), false)
end
lv_summary_ensprob() = EnsembleProblem(lv_prob(); prob_func = lv_sweep_prob_func, output_func = summary_output)
lv_summary_ens() = solve(lv_summary_ensprob(), Tsit5(), EnsembleSerial(); trajectories = 12)

# 1-D field ensemble: diffusion coefficient sweep
function heat1_prob_func(prob, ctx)
    return remake(prob; p = [0.1 * ctx.sim_id])
end
heat1_ens() = solve(EnsembleProblem(heat1_prob(); prob_func = heat1_prob_func), Tsit5(), EnsembleSerial(); trajectories = 6, saveat = 0.25)
heat2_ens() = solve(EnsembleProblem(heat2_prob(); prob_func = (prob, ctx) -> remake(prob; p = [0.05 * ctx.sim_id])), Tsit5(), EnsembleSerial(); trajectories = 4, saveat = 0.25)

# The k-th plot of a view (or of the parts of another session) and its canvas.
pl(v, k = 1) = v.state.plots[k]
cv(v, k = 1) = pl(v, k).canvas

end
