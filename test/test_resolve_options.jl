# What is known about the solver options of a finished run (src/resolve/): given ones are checked, assumed ones are
# called assumed, and even steps are explained by the work of the solver.
isdefined(@__MODULE__, :decay_prob) || include(joinpath(@__DIR__, "resolve_tools.jl"))
using SciMLBase: SecondOrderODEProblem

level(o) = SI.item_faithfulness(SI.resolved_item(:B, o)).level
level(a::SI.SolutionAdapter) = SI.item_faithfulness(SI.SolutionItem(:A, a)).level

@testset "options that did not matter in the original run stay assumed" begin
    # a harvest that never fired at the low capacity
    grow = ODEProblem((du, u, p, t) -> (du[1] = u[1] * (1 - u[1] / p[1]); nothing), [0.1], (0.0, 20.0), [1.0])
    harvest = DiscreteCallback((u, t, i) -> u[1] > 2, i -> (i.u[1] = 0.5))
    sol = solve(grow, Tsit5(); callback = harvest)
    a = checked(sol)
    @test a.resolving.baseline.status === :identical && level(a) === SI.Exact
    o = again(a, P1 => 3.0)
    @test level(o) === SI.AssumedOptions && SI.faith_label(SI.Faithfulness(SI.AssumedOptions)) == "Assumed options"
    @test any(contains("callback"), SI.item_faithfulness(SI.resolved_item(:B, o)).caveats)
    @test replay(o, grow).u == o.adapter.sol.u                             # the code gives what is shown
    right = again(checked(sol; solve_kwargs = (; callback = harvest)), P1 => 3.0)
    @test right.adapter.sol.u == solve(remake(grow; p = [3.0]), Tsit5(); callback = harvest).u
    @test right.adapter.sol.u[end] != o.adapter.sol.u[end]
    # other tolerances that end within a tenth of a percent
    near = checked(solve(decay_prob(), Tsit5(); reltol = 1.0e-4))
    near.resolving.baseline.status === :close && @test level(near) === SI.AssumedOptions
end

@testset "given options are checked, too" begin
    prob = ODEProblem((du, u, p, t) -> (du[1] = p[1] - p[2] * u[1]; nothing), [1.0], (0.0, 10.0), [1.0, 0.1])
    off = DiscreteCallback((u, t, i) -> t == 5.0, i -> (i.p[1] = 0.0))
    sol = solve(deepcopy(prob), Tsit5(); callback = off, tstops = [5.0])
    # the solution holds the parameters of the end, so the run cannot come out again
    a = saved(sol; solve_kwargs = (; callback = off, tstops = [5.0]))
    @test SI.needs_baseline(a) && SI.resolve_availability(a).ok
    SI.baseline_check(a)
    @test a.resolving.baseline.status === :differs && !SI.needs_baseline(a) && SI.resolve_availability(a).ok
    o = again(a, Symbol("p[2]") => 0.11)
    @test o.status === :done && any(startswith("with the given options"), o.notes)
    @test level(o) >= SI.Unverified && any(startswith("with the given options"), SI.item_faithfulness(SI.resolved_item(:B, o)).caveats)
    # with the problem as it was, everything fits
    a = checked(sol; prob, solve_kwargs = (; callback = off, tstops = [5.0]))
    o = again(a, Symbol("p[2]") => 0.11)
    @test a.resolving.baseline.status === :identical && isempty(o.notes) && SI._options_doubt(a) === nothing
    @test o.adapter.sol.u == solve(remake(prob; p = [1.0, 0.11]), Tsit5(); callback = off, tstops = [5.0]).u

    # a callback that remembers the first solve
    fired = Ref(false)
    once = DiscreteCallback((u, t, i) -> !fired[] && u[1] < 0.5, i -> (fired[] = true; i.u[1] = 1.0))
    sol = solve(decay_prob(), Tsit5(); callback = once)
    @test checked(sol; solve_kwargs = (; callback = once)).resolving.baseline.status === :differs

    # other noise is no contradiction
    sde = solve(TestModels.sde_prob(), EM(); dt = 0.01, seed = 3)
    @test !SI.needs_baseline(saved(sde; resolve = p -> solve(p, EM(); dt = 0.01)))
    @test SI.needs_baseline(saved(sde; solve_kwargs = (; dt = 0.01)))

    # the page: the check runs with the first change, and its result stays readable
    v = inspect(solve(deepcopy(prob), Tsit5(); callback = off, tstops = [5.0]); solve_kwargs = (; callback = off, tstops = [5.0]))
    st = v.state
    tr = SI.trial!(st, :A)
    @test last(SI._solve_detail(st, tr, :idle)) == "The first change also solves the unchanged run, to check the given options."
    SI.set_trial_value!(st, :A, only(d for d in SI.resolve_symbols(st.adapter) if d.name === Symbol("p[2]")), 0.11)
    wait(tr.resolver)
    lvl, text = SI._solve_detail(st, tr, tr.resolver.status[])
    @test tr.resolver.status[] === :done && lvl == "warn" && startswith(text, "With the given options, the unchanged problem")
    close(v)
end

@testset "even steps: chance, fixed steps or tstops" begin
    prob = decay_prob()
    grid = collect(0.0:0.05:10.0)
    by_stops = checked(solve(prob, Tsit5(); tstops = grid))
    @test by_stops.resolving.baseline.status === :identical && by_stops.resolving.steps === :stops
    @test haskey(SI._solve_options(by_stops), :tstops) && !haskey(SI._solve_options(by_stops), :dt)
    @test again(by_stops, P1 => 40.0).adapter.sol.u == solve(remake(prob; p = [40.0]), Tsit5(); tstops = grid).u
    fixed = checked(solve(prob, Tsit5(); adaptive = false, dt = 0.05))
    @test fixed.resolving.steps === :fixed && SI._solve_options(fixed).dt == 0.05
    @test again(fixed, P1 => 2.0).adapter.sol.u == solve(remake(prob; p = [2.0]), Tsit5(); adaptive = false, dt = 0.05).u
    # times rounded in single precision
    for t0 in (0.0f0, 1.0f0)
        p32 = ODEProblem((du, u, p, t) -> (du[1] = u[2]; du[2] = -p[1] * u[1]; nothing), Float32[1, 0], (t0, t0 + 20.0f0), Float32[1])
        a = checked(solve(p32, Tsit5(); adaptive = false, dt = 0.1f0))
        @test a.resolving.steps === :fixed && a.resolving.baseline.status === :identical
        @test again(a, P1 => 30.0).adapter.sol.u == solve(remake(p32; p = Float32[30]), Tsit5(); adaptive = false, dt = 0.1f0).u
    end
end

@testset "tiny states are compared at their own scale" begin
    osc = ODEProblem((du, u, p, t) -> (du[1] = u[2]; du[2] = -u[1]; nothing), [1.0e-14, 0.0], (0.0, 50.0), [1.0])
    a = checked(solve(osc, Tsit5(); reltol = 1.0e-10, abstol = 1.0e-24))
    @test a.resolving.baseline.status === :differs
    # rounding in a component that stays at zero is still no difference
    old = (; u = [[1.0, 0.0], [2.0, 1.0e-16]], t = [0.0, 1.0])
    new = (; u = [[1.0, 0.0], [2.0, 0.0]], t = [0.0, 1.0])
    @test SI._largest_difference(old, new, false)[1] < SI.IDENTICAL_MISMATCH
end

@testset "second-order and complex problems" begin
    so = SecondOrderODEProblem((ddu, du, u, p, t) -> (ddu[1] = -p[1] * u[1]; nothing), [0.0], [1.0], (0.0, 10.0), [4.0])
    a = checked(solve(so, Tsit5()))
    u0 = copy(so.u0)
    u0[2] = 2.0
    o = again(a, U2 => 2.0)
    @test o.status === :done && o.adapter.sol.u == solve(remake(so; u0), Tsit5()).u && so.u0[2] == 1.0
    @test replay(o, so).u == o.adapter.sol.u
    # a slider moves one real number
    cx = ODEProblem((u, p, t) -> [im * p[1] * u[1] - 0.1u[1]], [1.0 + 2.0im], (0.0, 5.0), [1.0])
    @test [d.name for d in SI.resolve_symbols(checked(solve(cx, Tsit5())))] == [P1]
end
