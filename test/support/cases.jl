# Every kind of run that the support table lists, one case each. `test_support.jl` runs them.
module SupportCases

using ..SupportHarness: Case, Moments
using SciMLBase
using SciMLBase: AutoSpecialize, CallbackSet, ContinuousCallback, DDEProblem, DiscreteCallback, DiscreteProblem, DynamicalODEProblem,
    ODEFunction, ODEProblem, RODEProblem, SDEFunction, SDEProblem, SecondOrderODEProblem, SplitODEProblem, VectorContinuousCallback, terminate!
using OrdinaryDiffEqTsit5: AutoTsit5, Tsit5
using OrdinaryDiffEqVerner: Vern7, Vern9
using OrdinaryDiffEqLowOrderRK: BS3, DP5, Euler, RK4
using OrdinaryDiffEqRosenbrock: OrdinaryDiffEqRosenbrock, Rodas5P, Rosenbrock23
using OrdinaryDiffEqSDIRK: ImplicitEuler, KenCarp4, TRBDF2
using OrdinaryDiffEqBDF: DFBDF, FBDF, QNDF
using OrdinaryDiffEqFIRK: RadauIIA5
using OrdinaryDiffEqDefault: OrdinaryDiffEqDefault
using OrdinaryDiffEqFunctionMap: FunctionMap
using OrdinaryDiffEqSymplecticRK: KahanLi8, VelocityVerlet
using OrdinaryDiffEqNonlinearSolve: BrownFullBasicInit
using StochasticDiffEq: EM, ImplicitEM, RandomEM, SOSRI, SRIW1, TauLeaping
using DelayDiffEq: MethodOfSteps
using JumpProcesses: ConstantRateJump, Direct, JumpProblem, MassActionJump, RegularJump, RSSA, SortingDirect, SSAStepper, VariableRateJump
using DiffEqCallbacks: ManifoldProjection, PeriodicCallback, PositiveDomain, PresetTimeCallback, SavedValues, SavingCallback, StepsizeLimiter, TerminateSteadyState
using RecursiveArrayTools: ArrayPartition
using ComponentArrays: ComponentVector
using StaticArrays: SA, SVector
using Sundials: CVODE_BDF, IDA
using LinearAlgebra: Diagonal
using SymbolicIndexingInterface: SymbolCache
using ModelingToolkitBase: ModelingToolkitBase as MTB
isdefined(@__MODULE__, :MTKModels) || include(joinpath(@__DIR__, "..", "mtk_models.jl"))
using .MTKModels: mtk_ball, mtk_bound, mtk_dae, mtk_lv, mtk_nested

const TIGHT = () -> (; reltol = 1.0e-8, abstol = 1.0e-8)
fixed(dt) = () -> (; dt, adaptive = false)
with(; kw...) = () -> (; reltol = 1.0e-8, abstol = 1.0e-8, kw...)

lv!(du, u, p, t) = (du[1] = p[1] * u[1] - p[2] * u[1] * u[2]; du[2] = -p[3] * u[2] + p[4] * u[1] * u[2]; nothing)
lv(u, p, t) = SA[p[1] * u[1] - p[2] * u[1] * u[2], -p[3] * u[2] + p[4] * u[1] * u[2]]
lv_nt!(du, u, p, t) = (du[1] = p.a * u[1] - p.b * u[1] * u[2]; du[2] = -p.c * u[2] + p.d * u[1] * u[2]; nothing)
const LV = [1.5, 1.0, 3.0, 1.0]
lv_prob(; u0 = [1.0, 1.0], tspan = (0.0, 5.0), p = copy(LV), kw...) = ODEProblem(lv!, u0, tspan, p; kw...)
rober!(du, u, p, t) = (du[1] = -p[1] * u[1] + p[3] * u[2] * u[3]; du[3] = p[2] * u[2]^2; du[2] = -du[1] - du[3]; nothing)
vdp!(du, u, p, t) = (du[1] = u[2]; du[2] = p[1] * ((1 - u[1]^2) * u[2] - u[1]); nothing)
decay!(du, u, p, t) = (du .= -p[1] .* u .+ p[2]; nothing)
decay_prob(; tspan = (0.0, 5.0), u0 = [2.0, 1.0], kw...) = ODEProblem(decay!, u0, tspan, [0.8, 0.3]; kw...)

cases = Case[]
add(name, group, prob, alg = nothing; kw...) = push!(cases, Case(; name, group, prob, alg, kw...))

# ---- solvers of ordinary differential equations -----------------------------------------------
add("Tsit5", :solvers, lv_prob, Tsit5; kw = TIGHT)
add("Tsit5, default tolerances", :solvers, lv_prob, Tsit5)
add("Vern7", :solvers, lv_prob, Vern7; kw = TIGHT)
add("Vern9, lazy interpolant", :solvers, lv_prob, Vern9; kw = TIGHT)
add("BS3", :solvers, lv_prob, BS3; kw = TIGHT)
add("DP5", :solvers, lv_prob, DP5; kw = TIGHT)
add("Euler, fixed step", :solvers, lv_prob, Euler; kw = fixed(0.01), compare = :same)
add("RK4, fixed step", :solvers, lv_prob, RK4; kw = fixed(0.05), compare = :same)
add("Tsit5, fixed step", :solvers, lv_prob, Tsit5; kw = fixed(0.05), compare = :same)

stiff() = ODEProblem(vdp!, [2.0, 0.0], (0.0, 3.0), [50.0])
for (n, a) in ("Rodas5P" => Rodas5P, "Rosenbrock23" => Rosenbrock23, "KenCarp4" => KenCarp4, "TRBDF2" => TRBDF2, "FBDF" => FBDF, "QNDF" => QNDF, "RadauIIA5" => RadauIIA5)
    add("$n, stiff", :stiff, stiff, a; kw = n == "Rosenbrock23" ? () -> (; reltol = 1.0e-6, abstol = 1.0e-6) : TIGHT, truth = Rodas5P)
end
add("default algorithm, stiff", :stiff, stiff; kw = TIGHT, truth = Rodas5P)
add("AutoTsit5(Rosenbrock23), stiff", :stiff, stiff, () -> AutoTsit5(Rosenbrock23()); kw = TIGHT, truth = Rodas5P)
add("ImplicitEuler, fixed step", :stiff, lv_prob, ImplicitEuler; kw = fixed(0.01), compare = :same)
add("CVODE_BDF (Sundials)", :stiff, stiff, CVODE_BDF; kw = TIGHT, truth = Rodas5P)
add("Robertson, Rodas5P", :stiff, () -> ODEProblem(rober!, [1.0, 0.0, 0.0], (0.0, 1.0e4), [0.04, 3.0e7, 1.0e4]), Rodas5P; kw = () -> (; reltol = 1.0e-8, abstol = 1.0e-10), truth = Rodas5P)

# ---- kinds of problems ------------------------------------------------------------------------
osc!(ddu, du, u, p, t) = (ddu .= -p[1] .* u; nothing)
osc_prob() = SecondOrderODEProblem(osc!, [0.0], [1.0], (0.0, 5.0), [4.0])
add("second order, Tsit5", :problems, osc_prob, Tsit5; kw = TIGHT)
add("second order, KahanLi8", :problems, osc_prob, KahanLi8; kw = () -> (; dt = 0.05), compare = :same, restarts = true)
add("second order, VelocityVerlet", :problems, osc_prob, VelocityVerlet; kw = () -> (; dt = 0.01), compare = :same, restarts = true)
add("dynamical, KahanLi8", :problems, () -> DynamicalODEProblem((dv, v, u, p, t) -> (dv .= -p[1] .* u; nothing), (du, v, u, p, t) -> (du .= v; nothing), [0.0], [1.0], (0.0, 5.0), [4.0]), KahanLi8; kw = () -> (; dt = 0.05), compare = :same, restarts = true)
add("split, KenCarp4", :problems, () -> SplitODEProblem((du, u, p, t) -> (du .= -p[1] .* u; nothing), (du, u, p, t) -> (du .= sin(t); nothing), [1.0, 2.0], (0.0, 5.0), [2.0]), KenCarp4; kw = TIGHT, truth = Rodas5P)
add("discrete map", :problems, () -> DiscreteProblem((du, u, p, t) -> (du[1] = p[1] * u[1] * (1 - u[1]); nothing), [0.3], (0, 60), [3.2]), FunctionMap; compare = :same, value = 2.9, ref_kw = (; dt = 1))
add("discrete map, whole numbers", :problems, () -> DiscreteProblem((du, u, p, t) -> (du[1] = mod(p[1] * u[1] + 1, 101); nothing), [7], (0, 60), [5]), FunctionMap; compare = :same, value = 3, ref_kw = (; dt = 1))
mass(alg = Rodas5P; kw...) = ODEProblem(ODEFunction((du, u, p, t) -> (du[1] = -p[1] * u[1] + 0.2u[2]; du[2] = u[1]^2 - u[2]; nothing); mass_matrix = [1.0 0; 0 0]), [1.0, 1.0], (0.0, 5.0), [0.7]; kw...)
add("mass-matrix DAE, Rodas5P", :problems, mass, Rodas5P; kw = TIGHT, truth = Rodas5P, edit_state = false)
add("mass-matrix DAE, FBDF", :problems, mass, FBDF; kw = TIGHT, truth = Rodas5P, edit_state = false)
massk() = ODEProblem(ODEFunction((du, u, p, t) -> (du[1] = -0.7u[1] + 0.2u[2]; du[2] = p[1] * u[1]^2 - u[2]; nothing); mass_matrix = [1.0 0; 0 0]), [1.0, 1.0], (0.0, 5.0), [1.0])
add("DAE whose algebraic equation has the parameter", :problems, massk, Rodas5P; kw = TIGHT, truth = Rodas5P, edit_state = false, ref_kw = (; initializealg = BrownFullBasicInit()))
add("DAE whose algebraic equation has the parameter, FBDF", :problems, massk, FBDF; kw = TIGHT, truth = Rodas5P, edit_state = false, ref_kw = (; initializealg = BrownFullBasicInit()))
add("backward in time", :problems, () -> lv_prob(; tspan = (5.0, 0.0)), Tsit5; kw = TIGHT)
add("explicit time dependence", :problems, () -> ODEProblem((du, u, p, t) -> (du[1] = p[1] * cos(3t) - u[1]; nothing), [0.0], (0.0, 6.0), [2.0]), Tsit5; kw = TIGHT)
add("no parameters", :problems, () -> ODEProblem((du, u, p, t) -> (du[1] = -u[1]; nothing), [1.0], (0.0, 5.0)), Tsit5; kw = TIGHT)
linear_dae() = SciMLBase.DAEProblem((r, du, u, p, t) -> (r[1] = du[1] + p[1] * u[1]; r[2] = u[2] - u[1]; nothing), [-1.0, -1.0], [1.0, 1.0], (0.0, 2.0), [1.0]; differential_vars = [true, false])
add("fully implicit DAE", :problems, linear_dae, DFBDF; kw = TIGHT, truth = DFBDF, truth_kw = (; reltol = 1.0e-10, abstol = 1.0e-10), ref_kw = (; initializealg = BrownFullBasicInit()))
add("fully implicit DAE, IDA (Sundials)", :problems, linear_dae, IDA; kw = TIGHT, truth = DFBDF, truth_kw = (; reltol = 1.0e-10, abstol = 1.0e-10), ref_kw = (; initializealg = BrownFullBasicInit()))

# ---- delay problems -----------------------------------------------------------------------------
hist(p, t; idxs = nothing) = idxs === nothing ? [0.5] : 0.5
hutch!(du, u, h, p, t) = (du[1] = p[1] * u[1] * (1 - h(p, t - p[2]; idxs = 1)); nothing)
hutch(; kw...) = DDEProblem(hutch!, [0.5], hist, (0.0, 8.0), [1.4, 1.0]; kw...)
const DT = () -> MethodOfSteps(Vern9(; lazy = false))
add("constant delay, Tsit5", :delay, () -> hutch(; constant_lags = [1.0]), () -> MethodOfSteps(Tsit5()); kw = TIGHT, truth = DT)
add("constant delay, BS3", :delay, () -> hutch(; constant_lags = [1.0]), () -> MethodOfSteps(BS3()); kw = () -> (; reltol = 1.0e-6, abstol = 1.0e-6), truth = DT)
add("constant delay, Rodas5P", :delay, () -> hutch(; constant_lags = [1.0]), () -> MethodOfSteps(Rodas5P()); kw = () -> (; reltol = 1.0e-6, abstol = 1.0e-6), truth = DT)
add("state-dependent delay", :delay, () -> DDEProblem((du, u, h, p, t) -> (du[1] = -p[1] * h(p, t - 0.5 - 0.2 * abs(u[1]); idxs = 1); nothing), [0.5], hist, (0.0, 6.0), [1.0]; dependent_lags = [(u, p, t) -> 0.5 + 0.2 * abs(u[1])]), () -> MethodOfSteps(Tsit5()); kw = () -> (; reltol = 1.0e-6, abstol = 1.0e-6), truth = DT, truth_kw = (; reltol = 1.0e-9, abstol = 1.0e-9))
add("delay with a dose", :delay, () -> hutch(; constant_lags = [1.0], callback = PresetTimeCallback([3.0], i -> (i.u[1] += 0.4))), () -> MethodOfSteps(Tsit5()); kw = TIGHT, truth = DT)
add("stochastic delay", :delay, () -> SciMLBase.SDDEProblem(hutch!, (du, u, h, p, t) -> (du .= 0.05; nothing), [0.5], hist, (0.0, 4.0), [1.4, 1.0]; constant_lags = [1.0]), () -> MethodOfSteps(EM()); kw = () -> (; dt = 0.01, seed = 1), compare = :noise)

# ---- noise ---------------------------------------------------------------------------------------
ou_moments = Moments(300) do u, p, t, tf
    e = exp(-p[1] * (tf - t))
    (u * e, p[2]^2 / (2p[1]) * (1 - e^2))
end
ou(; kw...) = SDEProblem((du, u, p, t) -> (du .= -p[1] .* u; nothing), (du, u, p, t) -> (du .= p[2]; nothing), [1.0], (0.0, 1.0), [1.0, 0.5]; kw...)
add("EM, fixed step", :noise, ou, EM; kw = () -> (; dt = 0.01, seed = 1), compare = :noise, moments = ou_moments)
add("SOSRI", :noise, ou, SOSRI; kw = () -> (; seed = 1, reltol = 1.0e-3, abstol = 1.0e-3), compare = :noise, moments = ou_moments)
add("SRIW1", :noise, ou, SRIW1; kw = () -> (; seed = 1, reltol = 1.0e-3, abstol = 1.0e-3), compare = :noise, moments = ou_moments)
add("ImplicitEM", :noise, ou, ImplicitEM; kw = () -> (; dt = 0.01, adaptive = false, seed = 1), compare = :noise, moments = ou_moments)
add("noise that is not diagonal, EM", :noise, () -> SDEProblem((du, u, p, t) -> (du .= -p[1] .* u; nothing), (g, u, p, t) -> (g .= [0.3 0.4; 0.1 0.0]; nothing), [1.0, 1.0], (0.0, 1.0), [1.0, 0.5]; noise_rate_prototype = zeros(2, 2)), EM; kw = () -> (; dt = 0.01, seed = 1), compare = :noise, moments = ou_moments)
add("scalar out-of-place noise", :noise, () -> SDEProblem((u, p, t) -> -p[1] * u, (u, p, t) -> p[2], 1.0, (0.0, 1.0), [1.0, 0.5]), SOSRI; kw = () -> (; seed = 1, reltol = 1.0e-3, abstol = 1.0e-3), compare = :noise, moments = ou_moments)
add("random ODE", :noise, () -> RODEProblem((du, u, p, t, W) -> (du[1] = -p[1] * u[1] + 0.1sin(W[1]); nothing), [1.0], (0.0, 2.0), [1.0]), RandomEM; kw = () -> (; dt = 0.01, seed = 1), compare = :noise)

# ---- jumps ----------------------------------------------------------------------------------------
birth_moments = Moments((u, p, t, tf) -> (u + p[1] * (tf - t), p[1] * (tf - t)), 300)
birth() = ConstantRateJump((u, p, t) -> p[1], i -> (i.u[1] += 1))
counts(tspan = (0.0, 5.0)) = DiscreteProblem([10], tspan, [6.0])
add("constant rate, Direct", :jumps, () -> JumpProblem(counts(), Direct(), birth()), SSAStepper; kw = () -> (; seed = 1), compare = :noise, moments = birth_moments)
add("constant rate, RSSA", :jumps, () -> JumpProblem(DiscreteProblem([10, 0], (0.0, 5.0), [6.0, 0.4]), SortingDirect(), birth(), ConstantRateJump((u, p, t) -> p[2] * u[2], i -> (i.u[2] -= 1)); dep_graph = [[1], [2]]), SSAStepper; kw = () -> (; seed = 1), compare = :noise, moments = birth_moments)
add("mass action", :jumps, () -> JumpProblem(DiscreteProblem([40, 0], (0.0, 3.0), [0.5]), Direct(), MassActionJump([[1 => 1]], [[1 => -1, 2 => 1]]; param_idxs = [1])), SSAStepper; kw = () -> (; seed = 1), compare = :noise, moments = Moments((u, p, t, tf) -> (q = exp(-p[1] * (tf - t)); (u * q, u * q * (1 - q))), 300))
add("jumps on an ODE, variable rate", :jumps, () -> JumpProblem(ODEProblem((du, u, p, t) -> (du[1] = 0.0; nothing), [0.0], (0.0, 5.0), [6.0]), Direct(), VariableRateJump((u, p, t) -> p[1], i -> (i.u[1] += 1))), Tsit5; kw = () -> (; seed = 1), compare = :noise, moments = birth_moments)
add("jumps on an ODE, constant rate", :jumps, () -> JumpProblem(ODEProblem((du, u, p, t) -> (du[1] = 0.0; nothing), [0.0], (0.0, 5.0), [6.0]), Direct(), birth()), Tsit5; kw = () -> (; seed = 1), compare = :noise, moments = birth_moments)
add("jumps on an SDE", :jumps, () -> JumpProblem(ou(), Direct(), ConstantRateJump((u, p, t) -> 3.0, i -> (i.u[1] += 0.1))), SOSRI; kw = () -> (; seed = 1), compare = :noise)
add("tau leaping", :jumps, () -> JumpProblem(DiscreteProblem([100], (0.0, 5.0), [0.2]), Direct(), RegularJump((out, u, p, t) -> (out[1] = p[1] * max(u[1], 0); nothing), (du, u, p, t, c, m) -> (du[1] = -c[1]; nothing), 1)), TauLeaping; kw = () -> (; dt = 0.05, seed = 1), compare = :noise)

# ---- types of the state and the parameters ------------------------------------------------------------
add("static vectors", :states, () -> ODEProblem(lv, SA[1.0, 1.0], (0.0, 5.0), SA[1.5, 1.0, 3.0, 1.0]), Tsit5; kw = TIGHT)
add("static vectors, Rodas5P", :states, () -> ODEProblem(lv, SA[1.0, 1.0], (0.0, 5.0), SA[1.5, 1.0, 3.0, 1.0]), Rodas5P; kw = TIGHT)
add("a number", :states, () -> ODEProblem((u, p, t) -> p * u * (1 - u), 0.1, (0.0, 6.0), 1.2), Tsit5; kw = TIGHT)
add("Float32", :states, () -> ODEProblem(lv!, Float32[1, 1], (0.0f0, 5.0f0), Float32.(LV)), Tsit5; kw = () -> (; reltol = 1.0f-4, abstol = 1.0f-4), truth_kw = (; reltol = 1.0f-6, abstol = 1.0f-6))
add("BigFloat", :states, () -> ODEProblem(lv!, big.([1.0, 1.0]), big.((0.0, 2.0)), big.(LV)), Tsit5; kw = TIGHT)
add("complex", :states, () -> ODEProblem((du, u, p, t) -> (du[1] = im * p[1] * u[1]; nothing), [1.0 + 0.0im], (0.0, 5.0), [2.0]), Tsit5; kw = TIGHT, edit_state = false)
add("matrix", :states, () -> ODEProblem((du, u, p, t) -> (du .= -p[1] .* u .+ p[2] .* reverse(u; dims = 1); nothing), [sin(i) + j / 5 for i in 1:6, j in 1:5], (0.0, 3.0), [0.8, 0.3]), Tsit5; kw = TIGHT)
add("ArrayPartition", :states, () -> ODEProblem(lv!, ArrayPartition([1.0], [1.0]), (0.0, 5.0), copy(LV)), Tsit5; kw = TIGHT)
add("ComponentArray", :states, () -> ODEProblem((du, u, p, t) -> (du.x = p.a * u.x - p.b * u.x * u.y; du.y = -p.c * u.y + p.d * u.x * u.y; nothing), ComponentVector(x = 1.0, y = 1.0), (0.0, 5.0), ComponentVector(a = 1.5, b = 1.0, c = 3.0, d = 1.0)), Tsit5; kw = TIGHT)
add("named states and parameters", :states, () -> ODEProblem(ODEFunction(lv!; sys = SymbolCache([:x, :y], [:a, :b, :c, :d], :t)), [1.0, 1.0], (0.0, 5.0), copy(LV)), Tsit5; kw = TIGHT)
add("parameters in a named tuple", :states, () -> ODEProblem(lv_nt!, [1.0, 1.0], (0.0, 5.0), (a = 1.5, b = 1.0, c = 3.0, d = 1.0)), Tsit5; kw = TIGHT)
add("parameters in a tuple", :states, () -> lv_prob(; p = (1.5, 1.0, 3.0, 1.0)), Tsit5; kw = TIGHT)

# ---- options of the solver ------------------------------------------------------------------------------
add("saveat", :options, lv_prob, Tsit5; kw = with(; saveat = 0.25))
add("save_idxs", :options, lv_prob, Tsit5; kw = with(; save_idxs = [2]))
add("save_everystep = false", :options, lv_prob, Tsit5; kw = with(; save_everystep = false))
add("save_start = false", :options, lv_prob, Tsit5; kw = with(; saveat = 0.25, save_start = false))
add("dense = false", :options, lv_prob, Tsit5; kw = with(; dense = false))
add("tstops, dtmax", :options, lv_prob, Tsit5; kw = with(; tstops = [1.0, 2.5], dtmax = 0.2))
add("d_discontinuities", :options, () -> ODEProblem((du, u, p, t) -> (du[1] = (t < 2 ? p[1] : -p[1]); nothing), [0.0], (0.0, 4.0), [1.0]), Tsit5; kw = with(; d_discontinuities = [2.0]), truth_kw = (; reltol = 1.0e-10, abstol = 1.0e-10, d_discontinuities = [2.0]))
add("isoutofdomain", :options, lv_prob, Tsit5; kw = with(; isoutofdomain = (u, p, t) -> any(<(0), u)))
add("abstol for each state", :options, lv_prob, Tsit5; kw = () -> (; reltol = 1.0e-8, abstol = [1.0e-9, 1.0e-8]))

# ---- callbacks ----------------------------------------------------------------------------------------------
ball(; kw...) = ODEProblem((du, u, p, t) -> (du[1] = u[2]; du[2] = -p[1]; nothing), [1.0, 0.0], (0.0, 2.0), [9.8]; callback = ContinuousCallback((u, t, i) -> u[1], i -> (i.u[2] = -0.8 * i.u[2])), kw...)
add("continuous: bouncing ball", :callbacks, ball, Tsit5; kw = TIGHT, edit_state = false)
add("continuous: bouncing ball, FBDF", :callbacks, ball, FBDF; kw = TIGHT, edit_state = false)
add("continuous: ends the run", :callbacks, () -> decay_prob(; callback = ContinuousCallback((u, t, i) -> u[1] - 0.6, terminate!)), Tsit5; kw = with(; dtmax = 0.05), value = 0.9, middle = 0.15)
add("vector: two walls", :callbacks, () -> ODEProblem((du, u, p, t) -> (du[1] = u[2]; du[2] = -p[1] * 0.1; nothing), [0.5, 1.0], (0.0, 3.0), [1.0]; callback = VectorContinuousCallback((out, u, t, i) -> (out[1] = u[1]; out[2] = u[1] - 1; nothing), (i, k) -> (i.u[2] = -i.u[2]), 2)), Tsit5; kw = TIGHT, edit_state = false)
add("discrete: dose at a stop", :callbacks, () -> decay_prob(; callback = DiscreteCallback((u, t, i) -> t == 3.0, i -> (i.u[1] += 1)), tstops = [3.0]), Tsit5; kw = TIGHT)
add("discrete: changes a parameter", :callbacks, () -> decay_prob(; callback = DiscreteCallback((u, t, i) -> t == 3.0, i -> (i.p[2] = 1.0)), tstops = [3.0]), Tsit5; kw = TIGHT)
add("discrete: changes the edited parameter", :callbacks, () -> decay_prob(; callback = DiscreteCallback((u, t, i) -> t == 1.0, i -> (i.p[1] *= 1.5)), tstops = [1.0]), Tsit5; kw = TIGHT)
add("callback given as an option", :callbacks, decay_prob, Tsit5; kw = with(; callback = DiscreteCallback((u, t, i) -> t == 3.0, i -> (i.u[1] += 1)), tstops = [3.0]))
add("preset times", :callbacks, () -> decay_prob(; callback = PresetTimeCallback([1.0, 3.5], i -> (i.u[1] += 1))), Tsit5; kw = TIGHT)
add("periodic", :callbacks, () -> decay_prob(; callback = PeriodicCallback(i -> (i.u[1] += 0.5), 0.7)), Tsit5; kw = TIGHT)
add("periodic, FBDF", :callbacks, () -> decay_prob(; callback = PeriodicCallback(i -> (i.u[1] += 0.5), 0.7)), FBDF; kw = TIGHT)
add("saving values", :callbacks, () -> decay_prob(; callback = SavingCallback((u, t, i) -> sum(u), SavedValues(Float64, Float64))), Tsit5; kw = TIGHT)
add("counter in a closure", :callbacks, () -> (n = Ref(0); decay_prob(; callback = DiscreteCallback((u, t, i) -> t in (1.0, 2.5, 4.0), i -> (n[] += 1; i.u[1] += 0.5n[])), tstops = [1.0, 2.5, 4.0])), Tsit5; kw = TIGHT)
add("projection on a manifold", :callbacks, () -> ODEProblem((du, u, p, t) -> (du[1] = u[2] * p[1]; du[2] = -u[1] * p[1]; nothing), [0.0, 1.0], (0.0, 5.0), [1.0]; callback = ManifoldProjection((r, u, p, t) -> (r[1] = u[1]^2 + u[2]^2 - 1; r[2] = 0; nothing); autodiff = OrdinaryDiffEqRosenbrock.AutoForwardDiff(), resid_prototype = zeros(2))), Tsit5; kw = TIGHT, edit_state = false)
add("step limiter", :callbacks, () -> decay_prob(; callback = StepsizeLimiter((u, p, t) -> 0.1)), Tsit5; kw = TIGHT)
add("ends at a steady state", :callbacks, () -> decay_prob(; tspan = (0.0, 100.0), callback = TerminateSteadyState(1.0e-4, 1.0e-4)), Tsit5; kw = TIGHT, edit_state = false, middle = 0.04)
add("two callbacks", :callbacks, () -> decay_prob(; callback = CallbackSet(ContinuousCallback((u, t, i) -> u[1] - 1.0, i -> (i.u[2] += 0.5)), PresetTimeCallback([2.5], i -> (i.u[1] += 1)))), Tsit5; kw = TIGHT)
add("changes the number of states", :callbacks, () -> ODEProblem((du, u, p, t) -> (du .= -p[1] .* u; nothing), [1.0], (0.0, 3.0), [0.5]; callback = DiscreteCallback((u, t, i) -> t == 2.0, i -> (resize!(i, 2); i.u[2] = 0.5)), tstops = [2.0]), Tsit5; kw = TIGHT)

# ---- ModelingToolkit ----------------------------------------------------------------------------------------------
function mtk(name, make; group = :mtk, tspan = (0.0, 5.0), alg = Tsit5, sym, val, kw...)
    sys = make()
    key = getproperty(sys, sym)
    add(name, group, () -> ODEProblem(sys, [], tspan), alg; kw = with(; dtmax = 0.2), sys, value = val, param = sym, editp = (p, x) -> _mtk_param(sys, p, key, x), kw...)
end
function _mtk_param(sys, p, key, x)
    q = deepcopy(p)
    MTB.setp(sys, key)(q, x)
    return q
end
mtk("model with observed quantities", mtk_lv; sym = :α, val = 1.2)
mtk("nested model", mtk_nested; sym = :g, val = 1.5)
mtk("model of a DAE", mtk_dae; sym = :a, val = 0.4, alg = Rodas5P, truth = Rodas5P, edit_state = false, restarts = true, ref_kw = (; initializealg = BrownFullBasicInit()))
mtk("model of a DAE, algebraic parameter", mtk_dae; sym = :k, val = 2.6, alg = Rodas5P, truth = Rodas5P, edit_state = false, restarts = true, ref_kw = (; initializealg = BrownFullBasicInit()))
mtk("initial value from a parameter", mtk_bound; sym = :k, val = 1.4)
mtk("model with an event", mtk_ball; sym = :g, val = 8.0, tspan = (0.0, 4.0), edit_state = false)

end
