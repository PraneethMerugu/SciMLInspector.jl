# The solver's steps of saved and live runs (src/plotting/steps.jl).
using Test
using SciMLInspector
using SciMLBase: SciMLBase, ContinuousCallback, DiscreteCallback, ODEProblem, SDEProblem, DDEProblem, DiscreteProblem, init, solve, step!, terminate!
using CommonSolve: CommonSolve
using OrdinaryDiffEqTsit5: Tsit5
using StochasticDiffEq: EM, SOSRI
using DelayDiffEq: MethodOfSteps
using JumpProcesses: ConstantRateJump, Direct, JumpProblem, SSAStepper
const SI = SciMLInspector
using .TestModels

vdp!(du, u, p, t) = (du[1] = u[2]; du[2] = p[1] * ((1 - u[1]^2) * u[2]) - u[1]; nothing)
vdp_prob(; tspan = (0.0, 30.0)) = ODEProblem(vdp!, [2.0, 0.0], tspan, [20.0])
fall!(du, u, p, t) = (du[1] = u[2]; du[2] = -p[1]; nothing)
ball_prob() = ODEProblem(fall!, [10.0, 0.0], (0.0, 6.0), [9.8])
bounce(; kw...) = ContinuousCallback((u, t, i) -> u[1], i -> (i.u[2] = -0.9i.u[2]); kw...)
sizes(sol; kw...) = SI.step_sizes(SI.SolutionAdapter(sol; kw...))

# accepted steps, and rejected attempts before each, from the solver itself
function replay_steps(prob, alg; kw...)
    i, tf = init(prob, alg; kw...), prob.tspan[2]
    t, dt, rejected, n = Float64[], Float64[], Int[], 0
    while i.tdir * i.t < i.tdir * tf
        t0 = i.t
        step!(i)
        push!(t, i.t)
        push!(dt, abs(i.t - t0))
        push!(rejected, i.stats.nreject - n)
        n = i.stats.nreject
    end
    return (; t, dt, rejected)
end

@testset "saved runs: every step was saved" begin
    for prob in (vdp_prob(), vdp_prob(; tspan = (30.0, 29.0)))
        ref = replay_steps(prob, Tsit5())
        for kw in ((;), (; dense = false), (; save_start = false), (; save_end = false))
            s = sizes(solve(prob, Tsit5(); kw...))
            @test s.known.ok && s.t == ref.t
            @test s.dt ≈ ref.dt
            @test s.rejected == sum(ref.rejected) && s.rejected_in === nothing      # how many, not where
            @test isempty(s.events)
        end
    end
    @test sum(replay_steps(vdp_prob(), Tsit5()).rejected) > 0
    s = sizes(solve(vdp_prob(), Tsit5(); adaptive = false, dt = 0.001, save_idxs = [1]))
    @test s.known.ok && all(≈(0.001), s.dt)
    s = sizes(solve(vdp_prob(), Tsit5(); maxiters = 20))
    @test s.known.ok && s.t[end] < 30
end

@testset "saved runs: steps that are not known" begin
    s = sizes(solve(vdp_prob(), Tsit5(); saveat = 0.5))
    @test !s.known.ok && occursin("evenly spaced", s.known.reason) && isempty(s.t) && isempty(s.dt) && s.rejected == 6
    s = sizes(solve(vdp_prob(), Tsit5(); saveat = [0.0, 1.0, 1.5, 30.0]))
    @test !s.known.ok && occursin("4 saved times for 352 steps", s.known.reason)
    @test !sizes(solve(vdp_prob(), Tsit5(); save_everystep = false)).known.ok
    s = sizes(solve(vdp_prob(), Tsit5(); saveat = 0.5, save_everystep = true))
    @test !s.known.ok && occursin("between the steps", s.known.reason)
    # dense says that the run can be interpolated, not that its times are the steps
    @test !sizes(solve(vdp_prob(), Tsit5(); saveat = 0.5, dense = true)).known.ok
    @test !SI.step_sizes(SummaryRunAdapter((; a = 1.0))).known.ok
    @test !SI.step_sizes(inspect(TestModels.lv_sweep_ens()).state.adapter).known.ok
    @test !sizes(solve(DiscreteProblem((u, p, t) -> 1.1u, 1.0, (0, 10)))).known.ok
end

@testset "saved runs: events" begin
    sol = solve(ball_prob(), Tsit5(); callback = bounce())
    s = sizes(sol)
    @test s.known.ok && length(s.t) == sol.stats.naccept
    @test s.events ≈ [sqrt(2 * 10 / 9.8) * (1 + 1.8), sqrt(2 * 10 / 9.8)] |> sort
    @test all(in(s.t), s.events)                             # a step ends at every event
    s = sizes(solve(ball_prob(), Tsit5(); callback = bounce(), saveat = 0.1))
    @test !s.known.ok && length(s.events) == 2               # known without the steps
    s = sizes(solve(ball_prob(), Tsit5(); callback = bounce(; save_positions = (false, false))))
    @test s.known.ok && isempty(s.events)                    # leaves no trace
end

@testset "stochastic and delay runs" begin
    s = sizes(TestModels.sde_sol())
    @test s.known.ok && length(s.t) == TestModels.sde_sol().stats.naccept
    @test !sizes(solve(TestModels.sde_prob(), SOSRI(); saveat = 0.1)).known.ok
    s = sizes(solve(TestModels.sde_prob(), EM(); dt = 0.01))
    @test s.known.ok && all(≈(0.01), s.dt)
    prob = DDEProblem((du, u, h, p, t) -> (du[1] = 5u[1] * (1 - h(p, t - 1)[1]); nothing), [0.5], (p, t; idxs = nothing) -> [0.5], (0.0, 20.0), [1.0]; constant_lags = [1.0])
    ref = replay_steps(prob, MethodOfSteps(Tsit5()))
    s = sizes(solve(prob, MethodOfSteps(Tsit5())))
    @test s.known.ok && s.t == ref.t && s.rejected == sum(ref.rejected) > 0
    jumps = JumpProblem(DiscreteProblem([10], (0.0, 5.0), [1.0]), Direct(), ConstantRateJump((u, p, t) -> p[1] * u[1], i -> (i.u[1] -= 1; nothing)))
    s = sizes(solve(jumps, SSAStepper(); seed = 1); prob = jumps)
    @test !s.known.ok && occursin("event to event", s.known.reason)
end

@testset "live runs know where steps were rejected" begin
    ref = replay_steps(vdp_prob(), Tsit5(); save_everystep = false, calck = true)
    v = inspect(vdp_prob(), Tsit5())
    ctrl, a = v.controller, v.state.adapter
    s = SI.step_sizes(a)
    @test s.known.ok && isempty(s.t) && isempty(s.events) && s.rejected == 0
    CommonSolve.step!(ctrl, 1000)
    s = SI.step_sizes(a)
    @test s.t == ref.t && s.dt ≈ ref.dt
    @test s.rejected_in == ref.rejected && s.rejected == sum(ref.rejected) > 0
    @test isempty(s.events)

    # a restarted run counts from its start
    SI.restart!(ctrl)
    @test SI.step_sizes(a).rejected == 0
    CommonSolve.step!(ctrl, 1000)
    again = SI.step_sizes(a)
    @test again.rejected == SI.active_integ(ctrl).stats.nreject == s.rejected

    # a rewind drops the steps after the checkpoint
    SI.restart!(ctrl)
    CommonSolve.step!(ctrl, 100)
    before = SI.step_sizes(a)
    SI.checkpoint!(ctrl)
    CommonSolve.step!(ctrl, 200)
    SI.rewind!(ctrl)
    after = SI.step_sizes(a)
    @test after.t == before.t && after.rejected_in == before.rejected_in
    CommonSolve.step!(ctrl, 1)
    @test length(SI.step_sizes(a).rejected_in) == 101
    close(v)

    # a bounded history keeps its columns together
    v = inspect(vdp_prob(), Tsit5(); max_history = 50)
    CommonSolve.step!(v.controller, 1000)
    s = SI.step_sizes(v.state.adapter)
    @test s.t == ref.t[(end - 48):end] && s.rejected_in == ref.rejected[(end - 48):end]
    close(v)
end

@testset "live runs: events are changes by callbacks and edits" begin
    v = inspect(ball_prob(), Tsit5(); init_kwargs = (; callback = bounce()))
    ctrl, a = v.controller, v.state.adapter
    CommonSolve.step!(ctrl, 1000)
    s = SI.step_sizes(a)
    @test s.known.ok && s.events ≈ sizes(solve(ball_prob(), Tsit5(); callback = bounce())).events
    close(v)

    slow = DiscreteCallback((u, t, i) -> t == 2, i -> (i.p[1] = 1.0))
    v = inspect(ball_prob(), Tsit5(); init_kwargs = (; callback = slow, tstops = [1.0, 2.0]))
    ctrl, a = v.controller, v.state.adapter
    while SI.active_integ(ctrl).t < 1
        CommonSolve.step!(ctrl, 1)
    end
    @test isempty(SI.step_sizes(a).events)
    SI.set_parameter!(ctrl, Symbol("p[1]"), 5.0)
    CommonSolve.step!(ctrl, 1000)
    @test SI.step_sizes(a).events == [1.0, 2.0]
    close(v)

    v = inspect(TestModels.lv_prob(), Tsit5())
    CommonSolve.step!(v.controller, 3)
    a = v.state.adapter
    SI.edit_state!(a, [3.0, 3.0])
    @test SI.step_sizes(a).events == [a.ts[end]]
    close(v)
    jumps = JumpProblem(DiscreteProblem([10], (0.0, 5.0), [1.0]), Direct(), ConstantRateJump((u, p, t) -> p[1] * u[1], i -> (i.u[1] -= 1; nothing)))
    v = inspect(jumps, SSAStepper())
    @test !SI.step_sizes(v.state.adapter).known.ok
    close(v)
end
