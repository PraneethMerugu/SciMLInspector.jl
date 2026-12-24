# Solving a finished run again (src/resolve/): what is assumed about the original solve, and the edits.
using Test
isdefined(@__MODULE__, :replay) || include(joinpath(@__DIR__, "resolve_tools.jl"))

@testset "ODE: the assumed options are checked first" begin
    prob = TestModels.lv_prob()
    a = saved(solve(prob, Tsit5()))
    @test SI.needs_baseline(a)
    @test !SI.resolve_availability(a).ok
    @test occursin("assumed options", message(() -> SI.plan_resolve(a, [:a => 2.0])))
    b = SI.baseline_check(a)
    @test b.status === :identical && b.mismatch == 0 && b.duration > 0
    @test SI.baseline_check(a) === b                         # kept
    @test SI.resolve_availability(a).ok && !SI.needs_baseline(a)

    o = again(a, :a => 2.0, :y => 1.5)
    ref = solve(remake(prob; p = [2.0, 1.0, 3.0, 1.0], u0 = [1.0, 1.5]), Tsit5())
    @test o.status === :done && isempty(o.message)
    @test o.adapter.sol.u == ref.u
    @test any(startswith("assumed options"), o.notes)
    @test a.sol.prob.p == TestModels.LV_P && a.prob.u0 == [1.0, 1.0]      # the original is untouched
    @test SI.resolve_run(SI.plan_resolve(a, [:a => 1.5])).adapter === a    # nothing changed: the run itself

    # edits of the new run come on top of its own, relative to the original
    c = SI.plan_resolve(o.adapter, (; b = 0.5, y = 1.0))
    @test SI.event_label.(c.edits) == ["a 1.5 → 2.0", "b 1.0 → 0.5"]
    @test SI.resolve_run(c).adapter.sol.u == solve(remake(prob; p = [2.0, 0.5, 3.0, 1.0]), Tsit5()).u

    @test occursin("unknown parameter or initial value", message(() -> SI.plan_resolve(a, [:nope => 1.0])))
    @test occursin("cannot be edited", message(() -> SI.plan_resolve(a, [:t => 1.0])))
    @test occursin("finite", message(() -> SI.plan_resolve(a, [:a => NaN])))
end

@testset "parameter containers" begin
    for (p, name, new) in (((; k = 1.0), :k, (; k = 2.0)), ((1.0, 5.0), P1, (2.0, 5.0)), (1.0, :p, 2.0), ([1, 5], P1, [1.5, 5]))
        prob = ODEProblem((u, p, t) -> -first(p) .* u, 1.0, (0.0, 1.0), p)
        a = checked(solve(prob, Tsit5()); prob)
        v = p isa Vector ? 1.5 : 2.0
        o = again(a, name => v, :u => 3.0)
        @test o.status === :done && o.adapter.sol.u == solve(remake(prob; p = new, u0 = 3.0), Tsit5()).u
        @test replay(o, prob).u == o.adapter.sol.u
    end
    prob = ODEProblem((u, p, t) -> -p.n .* u, 1.0, (0.0, 1.0), (; n = 2))
    a = checked(solve(prob, Tsit5()))
    @test occursin("whole number", message(() -> SI.plan_resolve(a, [:n => 2.5])))
    @test again(a, :n => 3.0).adapter.prob.p === (; n = 3)
end

@testset "a callback given to `solve` is missed without solve_kwargs" begin
    stop = DiscreteCallback((u, t, i) -> u[1] < 0.5, terminate!)
    sol = solve(decay_prob(), Tsit5(); callback = stop)
    a = checked(sol)
    why = SI.resolve_availability(a).reason
    @test occursin("Terminated", why) && occursin("solve_kwargs", why)

    # a state that jumps, without an early end
    kick = DiscreteCallback((u, t, i) -> t == 5, i -> (i.u[1] += 1))
    a = checked(solve(decay_prob(), Tsit5(); callback = kick, tstops = [5.0]))
    @test a.resolving.baseline.status === :differs && a.resolving.baseline.mismatch > 0.1

    # given, both are used again, and an early end is told apart from a stopped solve
    a = saved(sol; solve_kwargs = (; callback = stop))
    @test SI.resolve_availability(a).ok && SI.baseline_check(a).status === :identical
    o = again(a, P1 => 0.5)
    @test o.status === :done && o.adapter.sol.retcode == ReturnCode.Terminated
    @test any(n -> occursin("a callback of the model ended the run", n), o.notes)
    @test o.adapter.sol.t[end] > sol.t[end]
    @test SI.item_faithfulness(SI.resolved_item(:B, o)).level === SI.Exact   # the script takes the callback from `options`

    # one that is part of the problem needs nothing
    prob = decay_prob(; callback = stop, reltol = 1.0e-8)
    a = checked(solve(prob, Tsit5()))
    @test SI.baseline_passed(a)
    o = again(a, P1 => 0.5)
    @test o.adapter.sol.u == solve(remake(prob; p = [0.5]), Tsit5()).u
    @test replay(o, prob).u == o.adapter.sol.u
end

@testset "a callback that changes parameters or shares data with the model" begin
    off = DiscreteCallback((u, t, i) -> t == 5, i -> (i.p[1] = 0.0))
    kw = (; callback = off, tstops = [5.0])
    prob = decay_prob()
    sol = solve(prob, Tsit5(); kw...)
    @test sol.prob.p == [0.0]                               # `solve` changed the caller's problem
    @test !SI.baseline_passed(checked(sol))
    a = saved(sol; prob = decay_prob(), solve_kwargs = kw)
    @test SI.baseline_check(a).status === :identical
    for _ in 1:2                                            # the second solve starts from 1 again, too
        o = again(a, U1 => 2.0)
        @test o.adapter.sol(5.0)[1] ≈ 2exp(-5) rtol = 1.0e-3
        @test o.adapter.sol.u[end] ≈ o.adapter.sol(5.0) && o.adapter.prob.p == [1.0]
    end

    # the model reads what the callback writes; neither touches the caller's object
    speed = Ref(1.0)
    f = (du, u, p, t) -> (du[1] = -speed[] * p[1] * u[1]; nothing)
    slow = DiscreteCallback((u, t, i) -> t == 5, i -> (speed[] = 0.0))
    prob = ODEProblem(f, [1.0], (0.0, 10.0), [1.0])
    sol = solve(prob, Tsit5(); callback = slow, tstops = [5.0])
    speed[] = 1.0
    a = saved(sol; solve_kwargs = (; callback = slow, tstops = [5.0]))
    @test SI.baseline_check(a).status === :identical
    @test again(a, P1 => 0.5).adapter.sol.u[end][1] ≈ exp(-2.5) rtol = 1.0e-3
    @test speed[] == 1.0
end

@testset "tolerances and fixed steps" begin
    prob = TestModels.lorenz_prob()
    a = checked(solve(prob, Tsit5(); reltol = 1.0e-9, abstol = 1.0e-9))
    @test a.resolving.baseline.status === :differs
    @test occursin("reltol", SI.resolve_availability(a).reason)
    a = saved(a.sol; solve_kwargs = (; reltol = 1.0e-9, abstol = 1.0e-9))
    @test SI.baseline_check(a).status === :identical
    o = again(a, :ρ => 20.0)
    s = replay(o, prob)
    @test s.u == o.adapter.sol.u
    @test SI.item_faithfulness(SI.resolved_item(:B, o)) == SI.Faithfulness(SI.Exact)

    # steps of a fixed size are read off the run
    a = checked(solve(decay_prob(), Tsit5(); adaptive = false, dt = 0.25))
    @test a.resolving.baseline.status === :identical
    o = again(a, P1 => 0.3)
    @test o.adapter.sol.t == a.sol.t
    @test replay(o, decay_prob()).u == o.adapter.sol.u
end

@testset "what was saved: saveat, save_idxs, dense" begin
    prob = TestModels.lv_prob()
    for kw in ((; saveat = 0.5), (; saveat = [0.0, 0.3, 1.0, 7.5, 10.0]), (; saveat = 0.5, save_start = false), (; dense = false), (; saveat = 0.5, save_end = false, tspan = (0.0, 9.9)))
        pr = haskey(kw, :tspan) ? remake(prob; kw.tspan) : prob
        kw = Base.structdiff(kw, (; tspan = 0))
        a = checked(solve(pr, Tsit5(); kw...))
        @test a.resolving.baseline.status === :identical
        o = again(a, :a => 2.0)
        ref = solve(remake(pr; p = [2.0, 1.0, 3.0, 1.0]), Tsit5(); kw...)
        @test o.adapter.sol.t == ref.t
        @test o.adapter.sol.u ≈ ref.u rtol = 1.0e-12
        @test replay(o, pr).u ≈ ref.u rtol = 1.0e-12
    end
    # an event is recorded besides the grid, and moves with the parameters
    ball = ODEProblem((du, u, p, t) -> (du[1] = u[2]; du[2] = -p[1]; nothing), [10.0, 0.0], (0.0, 6.0), [9.8])
    bounce = ContinuousCallback((u, t, i) -> u[1], i -> (i.u[2] = -0.9i.u[2]))
    a = saved(solve(ball, Tsit5(); callback = bounce, saveat = 0.1); solve_kwargs = (; callback = bounce))
    @test SI._inferred_options(a) == (; saveat = 0.1) && SI.baseline_check(a).status === :identical
    @test again(a, P1 => 5.0).adapter.sol.t == solve(remake(ball; p = [5.0]), Tsit5(); callback = bounce, saveat = 0.1).t
    # backwards in time, and a field
    back = remake(decay_prob(); tspan = (5.0, 0.0))
    for a in (checked(solve(back, Tsit5())), checked(solve(back, Tsit5(); saveat = 0.25)), checked(TestModels.heat2_sol()))
        @test a.resolving.baseline.status === :identical
        o = again(a, P1 => 0.3)
        @test o.status === :done && o.adapter.sol.t[end] == a.sol.t[end]
        @test again(a, P1 => 0.3).adapter.sol.u == o.adapter.sol.u
    end
    # a run that was stopped may go on longer with other values: the saved times go on, too
    a = saved(solve(decay_prob(), Tsit5(); saveat = [0.0, 0.1, 0.2, 0.25, 0.3, 0.4, 0.5, 0.6], callback = DiscreteCallback((u, t, i) -> u[1] < 0.5, terminate!)))
    @test SI._inferred_options(a).saveat[end] == 10.0

    # three states, two of them saved: found by their start values
    prob = ODEProblem((du, u, p, t) -> (du .= -p[1] .* u; nothing), [1.0, 2.0, 3.0], (0.0, 1.0), [1.0])
    a = checked(solve(prob, Tsit5(); save_idxs = [3, 1]))
    @test a.resolving.baseline.status === :identical
    @test count(d -> d.kind === :state, SI.resolve_symbols(a)) == 3
    o = again(a, U2 => 5.0, Symbol("u[3]") => 4.0)
    @test o.status === :done && o.adapter.prob.u0 == [1.0, 5.0, 4.0] && o.adapter.sol.u[1] == [4.0, 1.0]
    # the script saves all states, because it numbers them as the problem does
    @test [u[[3, 1]] for u in replay(o, prob).u] == o.adapter.sol.u
    same = ODEProblem(prob.f, [1.0, 1.0, 3.0], (0.0, 1.0), [1.0])
    a = saved(solve(same, Tsit5(); save_idxs = [1, 3]))
    @test occursin("save_idxs", SI.resolve_availability(a).reason) && !SI.needs_baseline(a)
    @test SI.baseline_check(saved(a.sol; solve_kwargs = (; save_idxs = [1, 3]))).status === :identical
end

@testset "a function instead of options" begin
    a = saved(TestModels.lorenz_sol(); resolve = prob -> solve(prob, Tsit5(); reltol = 1.0e-7))
    @test SI.resolve_availability(a).ok
    o = again(a, :ρ => 20.0)
    ref = solve(remake(TestModels.lorenz_prob(); p = [10.0, 20.0, 8 / 3]), Tsit5(); reltol = 1.0e-7)
    @test o.adapter.sol.u == ref.u
    signal = SI.stop!(SI.StopSignal())
    @test SI.resolve_run(SI.plan_resolve(a, [:ρ => 20.0]); signal).status === :cancelled
    @test_throws ArgumentError SI.ResolveSettings((; reltol = 1.0e-3), identity)
    v = inspect(a.sol; solve_kwargs = (; reltol = 1.0e-7))
    @test SI.resolve_availability(v.state.adapter).ok && v.state.adapter.resolving.kwargs == (; reltol = 1.0e-7)
    v = inspect(a.sol, a.sol; solve_kwargs = (nothing, (; reltol = 1.0e-7)))
    @test [SI.resolve_availability(SI.run_adapter(it)).ok for it in v.state.items] == [false, true]
    @test_throws ArgumentError inspect(a.sol, a.sol; solve_kwargs = ((;),))
end
