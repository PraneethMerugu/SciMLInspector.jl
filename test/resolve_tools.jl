# Helpers of the tests that solve a finished run again.
using Test
using SciMLInspector
using SciMLBase: SciMLBase, CallbackSet, ContinuousCallback, DiscreteCallback, ODEFunction, ODEProblem, ReturnCode, SDEProblem,
    DDEProblem, DiscreteProblem, remake, solve, terminate!
using SymbolicIndexingInterface: SymbolCache
using OrdinaryDiffEqTsit5: Tsit5
using OrdinaryDiffEqRosenbrock: Rodas5P
using OrdinaryDiffEqNonlinearSolve: BrownFullBasicInit
using StochasticDiffEq: EM, SOSRI, WienerProcess
using DelayDiffEq: MethodOfSteps
using JumpProcesses: ConstantRateJump, Direct, JumpProblem, SSAStepper, VariableRateJump
const SI = SciMLInspector
using .TestModels

isdefined(@__MODULE__, :run_script) || include(joinpath(@__DIR__, "export_sandbox.jl"))
isdefined(@__MODULE__, :MTKModels) || include(joinpath(@__DIR__, "mtk_models.jl"))
using .MTKModels: mtk_ball, mtk_bound, mtk_dae

saved(sol; prob = sol.prob, solve_kwargs = nothing, resolve = nothing) = SI.SolutionAdapter(sol; prob, resolving = SI.ResolveSettings(solve_kwargs, resolve))
checked(sol; kw...) = (a = saved(sol; kw...); SI.baseline_check(a); a)
again(a, edits...) = SI.resolve_run(SI.plan_resolve(a, edits))
message(f) = try
    f()
    ""
catch e
    e isa ArgumentError ? e.msg : rethrow()
end
"""Export the re-solved run and run the script on the original problem."""
function replay(o, prob; kw...)
    it = SI.resolved_item(:B, o)
    io = IOBuffer()
    foreach(p -> println(io, "using ", p), SI.export_packages(it, it.adapter))
    SI.export_solve(io, it, it.adapter)
    return Base.invokelatest(getglobal, run_script(String(take!(io)), prob; kw...), :sol)
end
const P1, U1, U2 = Symbol("p[1]"), Symbol("u[1]"), Symbol("u[2]")

decay!(du, u, p, t) = (du[1] = -p[1] * u[1]; nothing)
decay_prob(; kw...) = ODEProblem(decay!, [1.0], (0.0, 10.0), [1.0]; kw...)
