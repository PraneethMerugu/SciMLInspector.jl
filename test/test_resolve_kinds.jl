# Solving a finished run again (src/resolve/), by problem type, and the exported code.
using Test
isdefined(@__MODULE__, :replay) || include(joinpath(@__DIR__, "resolve_tools.jl"))

@testset "SDE: the seed is used again" begin
    prob = TestModels.sde_prob()
    sol = solve(prob, SOSRI())
    a = checked(sol)
    @test a.resolving.baseline.status === :identical
    o = again(a, :a => 1.6)
    @test o.status === :done && o.adapter.sol.seed == sol.seed
    @test any(n -> occursin("same seed, but the noise still changes", n), o.notes)
    @test o.adapter.sol.u == solve(remake(prob; p = [1.6, 1.0, 3.0, 1.0]), SOSRI(); seed = sol.seed).u
    @test replay(o, prob).u == o.adapter.sol.u

    sol = solve(prob, EM(); dt = 0.01, saveat = 0.1)
    a = checked(sol)
    @test a.resolving.baseline.status === :identical      # `dt` from the number of steps
    o = again(a, :a => 1.6)
    @test "same seed and the same noise" in o.notes
    @test o.adapter.sol.W.W[end] == sol.W.W[end]

    prob = SDEProblem((u, p, t) -> p[1] * u, (u, p, t) -> 0.1u, 1.0, (0.0, 1.0), [1.0]; noise = WienerProcess(0.0, 0.0, 0.0))
    a = checked(solve(prob, SOSRI()))
    @test a.resolving.baseline.status === :identical
    o = again(a, P1 => 0.5)
    @test o.status === :done && any(contains("noise given with the problem"), o.notes)
    @test replay(o, prob).u == o.adapter.sol.u
end

const HUTCH = (du, u, h, p, t) -> (du[1] = p[1] * u[1] * (1 - h(p, t - p[2])[1]); nothing)
@testset "DDE" begin
    prob = DDEProblem(HUTCH, [0.5], (p, t; idxs = nothing) -> idxs === nothing ? [0.5] : 0.5, (0.0, 10.0), [1.0, 1.0]; constant_lags = [1.0])
    a = checked(solve(prob, MethodOfSteps(Tsit5())))
    @test a.resolving.baseline.status === :identical
    o = again(a, Symbol("p[2]") => 1.4, U1 => 0.8)
    @test o.status === :done && o.adapter.sol.u[1] == [0.8]
    @test any(startswith("constant_lags stay 1.0"), o.notes) && any(contains("history"), o.notes)
    s = replay(o, prob)
    @test s.u == o.adapter.sol.u
    # it reports Success although a callback stopped it
    stop = DiscreteCallback((u, t, i) -> t > 5, terminate!)
    @test !SI.baseline_passed(checked(solve(prob, MethodOfSteps(Tsit5()); callback = stop)))
    signal = SI.StopSignal(; time_limit = 0)
    @test SI.resolve_run(SI.plan_resolve(a, [P1 => 1.1]); signal).status === :timeout
end

@testset "mass-matrix DAE" begin
    f = ODEFunction((du, u, p, t) -> (du[1] = -u[1] + u[2]; du[2] = u[2] - p[1] * u[1]^2; nothing); mass_matrix = [1.0 0.0; 0.0 0.0])
    prob = ODEProblem(f, [0.8, 0.64], (0.0, 6.0), [1.0])
    a = checked(solve(prob, Rodas5P()))
    @test SI.baseline_passed(a)
    o = again(a, P1 => 1.1)
    # the default of the solver only checks the start values: they are repaired, and the script says how
    @test o.status === :done && o.adapter.sol.u[1] ≈ [0.8, 1.1 * 0.64]
    @test any(contains("BrownFullBasicInit"), o.notes)
    @test replay(o, prob).u == o.adapter.sol.u
    a = checked(solve(prob, Rodas5P()); solve_kwargs = (; initializealg = BrownFullBasicInit()))
    o = again(a, P1 => 1.1)
    @test o.status === :done && o.adapter.sol.u[1] ≈ [0.8, 1.1 * 0.64]
    @test any(n -> occursin("start values set by the model: u[2] 0.64 → 0.704", n), o.notes)
    @test replay(o, prob).u == o.adapter.sol.u
    @test again(a, U2 => 3.0).status === :rejected       # the algebraic state follows from the other
end

@testset "ModelingToolkit" begin
    sys = mtk_bound()
    prob = ODEProblem(sys, [], (0.0, 5.0))
    a = checked(solve(prob, Tsit5()))
    @test a.resolving.baseline.status === :identical
    o = again(a, :x0 => 3.0, :y => 2.0)
    @test o.status === :done && o.adapter.sol[sys.x][1] == 3.0 && o.adapter.sol[sys.y][1] == 2.0
    @test any(n -> occursin("x 2.0 → 3.0", n), o.notes)
    s = replay(o, prob; sys)
    @test s[sys.x] == o.adapter.sol[sys.x]
    o = again(a, :x => 7.0)                              # fixed by the parameter x0
    @test o.status === :rejected && occursin("x = 7.0 did not hold", o.message) && o.adapter === nothing

    byname = Dict(d.name => d for d in SI.resolve_symbols(a))
    @test extrema(SI.resolve_range(a, byname[:k])) == (0.5, 4.0)
    r = SI.resolve_range(a, byname[:r])
    @test r[1] == 1.0e-4 && r[end] == 1.0 && r[2] / r[1] ≈ r[end] / r[end - 1]
    @test SI.resolve_range(a, byname[:x0]) == SI._param_range(2.0)
    @test SI.resolve_value(o.plan.adapter, byname[:k]) == 1.0

    sys = mtk_dae()
    prob = ODEProblem(sys, [], (0.0, 5.0); guesses = [sys.z => 1.0])
    a = checked(solve(prob, Rodas5P()))
    o = again(a, :k => 3.0)
    x, z = o.adapter.sol[sys.x][1], o.adapter.sol[sys.z][1]
    @test o.status === :done && x == 1.0 && z^3 + z ≈ 3x
    s = replay(o, prob; sys)
    @test s[sys.z] ≈ o.adapter.sol[sys.z] rtol = 1.0e-10

    # an event of the model is in its problem
    sys = mtk_ball()
    prob = ODEProblem(sys, [], (0.0, 6.0))
    a = checked(solve(prob, Tsit5()))
    @test a.resolving.baseline.status === :identical
    o = again(a, :g => 5.0, :x => 5.0)
    ref = solve(remake(prob; p = [sys.g => 5.0], u0 = [sys.x => 5.0]), Tsit5())
    @test o.adapter.sol[sys.x] == ref[sys.x] && minimum(ref[sys.x]) > -1.0e-6
    @test replay(o, prob; sys)[sys.x] == ref[sys.x]
end

@testset "jumps" begin
    death = ConstantRateJump((u, p, t) -> p[1] * u[1], i -> (i.u[1] -= 1; nothing))
    prob = JumpProblem(DiscreteProblem([100], (0.0, 5.0), [1.0]), Direct(), death)
    sol = solve(prob, SSAStepper(); seed = 3)
    @test occursin("inspect(jump_prob, sol)", SI.resolve_availability(saved(sol)).reason)
    @test occursin("seed", SI.resolve_availability(saved(sol; prob)).reason)
    a = saved(sol; prob, solve_kwargs = (; seed = 3))
    @test SI.baseline_check(a).status === :identical
    o = again(a, P1 => 2.0, U1 => 50)
    @test o.status === :done && o.adapter.sol.u[1] == [50] && o.adapter.sol.u[end] == [0]
    @test o.adapter.sol.t == solve(remake(prob; p = [2.0], u0 = [50]), SSAStepper(); seed = 3).t
    @test replay(o, prob).t == o.adapter.sol.t
    @test occursin("whole number", message(() -> SI.plan_resolve(a, [U1 => 50.5])))
    @test prob.prob.p == [1.0] && prob.prob.u0 == [100]

    # other noise, but the same for every value
    a = saved(sol; prob, solve_kwargs = (;))
    @test SI.baseline_check(a).status === :differs && occursin("another seed", a.resolving.baseline.message)
    @test again(a, P1 => 2.0).adapter.sol.t == again(a, P1 => 2.0).adapter.sol.t

    inner = ODEProblem((du, u, p, t) -> (du[1] = 0.0; nothing), [20.0], (0.0, 1.0), [1.0])
    prob = JumpProblem(inner, Direct(), VariableRateJump((u, p, t) -> p[1] * u[1], i -> (i.u[1] -= 1; nothing)))
    sol = solve(prob, Tsit5(); seed = 2)
    @test !SI.resolve_availability(saved(sol)).ok
    a = saved(sol; prob, solve_kwargs = (; seed = 2))
    @test SI.baseline_check(a).status === :identical
    @test [d.name for d in SI.resolve_symbols(a)] == [U1, P1]
    o = again(a, U1 => 10.0)
    @test o.status === :done && o.adapter.sol.u[1][1] == 10.0
    @test replay(o, prob).t == o.adapter.sol.t
end

@testset "failures keep their reason" begin
    prob = ODEProblem((u, p, t) -> p > 1.5 ? u^2 : -u, 1.0, (0.0, 5.0), 1.0)
    a = checked(solve(prob, Tsit5()))
    o = again(a, :p => 2.0)                               # blows up at t = 1
    @test o.status === :failed && !isempty(o.message)
    @test o.adapter !== nothing && 0.9 < o.adapter.sol.t[end] < 1.1
    prob = ODEProblem((u, p, t) -> p > 1.5 ? error("no such regime") : -u, 1.0, (0.0, 5.0), 1.0)
    o = again(checked(solve(prob, Tsit5())), :p => 2.0)
    @test o.status === :failed && o.message == "no such regime" && o.adapter === nothing

    @test occursin("no problem", SI.resolve_availability(saved(TestModels.lv_sol(); prob = nothing)).reason)
    @test !SI.resolve_availability(SummaryRunAdapter((; a = 1.0))).ok
end

@testset "exported code of a run whose options were checked" begin
    v = inspect(TestModels.heat1_sol())
    it = SI.active_item(v.state)
    @test occursin("remake(prob; u0", export_item(v.state; plot = false))
    SI.baseline_check(v.state.adapter)
    @test SI.item_faithfulness(it).level === SI.Exact
    @test occursin("gives the same run", only(SI.item_faithfulness(it).caveats))
    m = run_script(export_item(v.state; plot = false), TestModels.heat1_prob())
    @test m.sol.t == v.state.adapter.sol.t
    @test m.sol.u ≈ v.state.adapter.sol.u rtol = 1.0e-12
end
