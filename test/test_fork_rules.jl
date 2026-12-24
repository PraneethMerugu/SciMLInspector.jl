# Fork rules on the built-in problem types: `plan_fork` (pure, feeds the dialog) and
# `execute_fork`. The delay and DAE cases mirror test_fork_problem_types.jl.
using Test
using SciMLInspector
using SciMLBase: SciMLBase, DAEProblem, DDEProblem, DiscreteProblem, NonlinearProblem, ODEFunction, ODEProblem, SDEProblem, init, remake, solve
using CommonSolve: CommonSolve
using DelayDiffEq: MethodOfSteps
using JumpProcesses: ConstantRateJump, Direct, JumpProblem, SSAStepper
using OrdinaryDiffEqNonlinearSolve: BrownFullBasicInit
using OrdinaryDiffEqRosenbrock: Rodas5P
using OrdinaryDiffEqTsit5: Tsit5
using StochasticDiffEq: SOSRI
using .TestModels
const SI = SciMLInspector

rule_adapter(prob, alg; kw...) = IntegratorAdapter(init(deepcopy(prob), alg; kw...); prob, alg, init_kwargs = values(kw))
advance!(integ, t) = (while integ.t < t; CommonSolve.step!(integ); end; integ)
function fork_error(f)
    try
        f()
    catch e
        return e isa ArgumentError ? e.msg : rethrow()
    end
    return "no error"
end

@testset "ODE: plan is pure, execute continues the run" begin
    prob = TestModels.lv_prob()
    a = rule_adapter(prob, Tsit5())
    integ = advance!(a.integ, 3.0)
    pt = SI.fork_point(a)
    rule = SI.fork_rule(a)
    @test rule === SI.ODEForkRule()
    u0, p0 = copy(integ.u), copy(integ.p)
    plan = SI.plan_fork(rule, a, pt; edits = [:b => 0.5, "x" => 2.0, :c => 3.0])
    @test plan.p == [1.5, 0.5, 3.0, 1.0] && plan.u == [2.0, u0[2]]
    @test SI.event_label.(plan.edits) == ["b 1.0 → 0.5", "x $(SI._fmt(u0[1])) → 2.0"]      # c is unchanged
    @test integ.u == u0 && integ.p == p0 && pt.p == p0 && pt.u == u0 && prob.p == TestModels.LV_P
    @test plan.faithfulness.level === SI.Exact && plan.seed === nothing
    b = SI.execute_fork(rule, a, plan)
    @test b.t == pt.t && b.u == plan.u && b.p == plan.p && b.p !== plan.p
    # reference: the edited problem from the same state
    ref = solve(remake(prob; u0 = plan.u, p = plan.p, tspan = (pt.t, 10.0)), Tsit5(); abstol = 1.0e-10, reltol = 1.0e-10)
    advance!(b, 6.0)
    @test b.u ≈ ref(b.t) rtol = 1.0e-2
    @test SI.plan_fork(rule, a, pt; edits = (; a = 2.0)).p[1] == 2.0          # NamedTuple edits
    @test occursin("unknown", fork_error(() -> SI.plan_fork(rule, a, pt; edits = [:nope => 1.0])))
    @test occursin("finite", fork_error(() -> SI.plan_fork(rule, a, pt; edits = [:b => Inf])))
    while integ.t < 10.0
        CommonSolve.step!(integ)
    end
    av = SI.can_fork(rule, a, SI.fork_point(a))
    @test !av.ok && occursin("end of the time span", av.reason)
    @test SI.can_fork(rule, a, pt).ok                                         # the earlier point still works
end

@testset "parameter containers: plain vector, NamedTuple, scalar" begin
    a = rule_adapter(TestModels.lv_plain_prob(), Tsit5())
    @test SI.plan_fork(SI.fork_rule(a), a, SI.fork_point(a); edits = [Symbol("p[2]") => 0.5]).p == [1.5, 0.5, 3.0, 1.0]
    n = rule_adapter(TestModels.lv_nt_prob(), Tsit5())
    @test SI.plan_fork(SI.fork_rule(n), n, SI.fork_point(n); edits = [:c => 2]).p == (a = 1.5, b = 1.0, c = 2.0, d = 1.0)
    s = rule_adapter(ODEProblem((u, p, t) -> -p * u, 1.0, (0.0, 1.0), 2.0), Tsit5())
    plan = SI.plan_fork(SI.fork_rule(s), s, SI.fork_point(s); edits = [:p => 3.0, :u => 0.5])
    @test plan.p == 3.0 && plan.u == 0.5
end

fr_hist(p, t; idxs = nothing) = idxs === nothing ? [0.5] : 0.5
fr_hutch!(du, u, h, p, t) = (du[1] = p[1] * u[1] * (1 - h(p, t - p[2]; idxs = 1)); nothing)
fr_dde() = DDEProblem(fr_hutch!, [0.5], fr_hist, (0.0, 12.0), [1.8, 1.0]; constant_lags = [1.0])
const FR_DDE_ALG = MethodOfSteps(Tsit5())

@testset "DDE: history comes from the parent, and nested forks chain" begin
    ref = solve(fr_dde(), FR_DDE_ALG; abstol = 1.0e-9, reltol = 1.0e-9)
    a = rule_adapter(fr_dde(), FR_DDE_ALG)
    integ = advance!(a.integ, 3.0)
    pt = SI.fork_point(a)
    rule = SI.fork_rule(a)
    @test rule === SI.DDEForkRule()
    # the point is self-contained: what happens to the parent afterwards does not matter
    advance!(integ, 5.0)
    integ.p[1] = 0.1
    advance!(integ, 7.0)
    plan = SI.plan_fork(rule, a, pt)
    @test plan.extra.h isa SI.ForkHistory && any(startswith("history from A"), plan.notes)
    b = SI.execute_fork(rule, a, plan)
    advance!(b, 5.0)
    bb = IntegratorAdapter(b; prob = a.prob, alg = a.alg)
    c = SI.execute_fork(rule, bb, SI.plan_fork(rule, bb, SI.fork_point(bb; id = :B)))
    @test c.sol.prob.h.h0 isa SI.ForkHistory
    advance!(c, 8.0)
    @test c.u[1] ≈ ref(c.t)[1] rtol = 2.0e-2
    note = SI.plan_fork(rule, a, pt; edits = [Symbol("p[2]") => 1.4]).notes[end]
    @test occursin("constant_lags stay 1.0", note)

    sparse = rule_adapter(fr_dde(), FR_DDE_ALG; save_everystep = false)
    advance!(sparse.integ, 3.0)
    @test occursin("save_everystep", fork_error(() -> SI.plan_fork(rule, sparse, SI.fork_point(sparse))))
end

fr_dae!(du, u, p, t) = (du[1] = -u[1] + u[2]; du[2] = u[2] - p[1] * u[1]^2; nothing)
fr_dae() = ODEProblem(ODEFunction(fr_dae!; mass_matrix = [1.0 0.0; 0.0 0.0]), [0.8, 0.64], (0.0, 6.0), [1.0])
const FR_PK = Symbol("p[1]")

@testset "DAE: edits are checked or re-solved" begin
    a = rule_adapter(fr_dae(), Rodas5P())
    advance!(a.integ, 1.2)
    pt = SI.fork_point(a)
    rule = SI.fork_rule(a)
    @test rule == SI.DAEForkRule(BrownFullBasicInit())               # the default of the solver only checks
    # a rule that only checks refuses an edit that breaks the constraint
    @test occursin("algebraic equations would be violated", fork_error(() -> SI.plan_fork(SI.DAEForkRule(nothing), a, pt; edits = [FR_PK => 1.6])))
    plain = SI.execute_fork(rule, a, SI.plan_fork(rule, a, pt))
    advance!(plain, 3.0)
    @test abs(plain.u[2] - plain.u[1]^2) < 1.0e-6

    fix = SI.DAEForkRule(BrownFullBasicInit())                       # chosen for this fork only
    plan = SI.plan_fork(fix, a, pt; edits = [FR_PK => 1.6])
    @test any(contains("BrownFullBasicInit"), plan.notes)
    b = SI.execute_fork(fix, a, plan)
    @test b.u ≈ [pt.u[1], 1.6 * pt.u[1]^2] atol = 1.0e-8
    ev = SI.reinit_event(fix, a, plan, b)
    @test ev isa SI.Reinitialized
    @test ev.max_change ≈ 0.6 * pt.u[1]^2 rtol = 1.0e-4
    advance!(b, 3.0)
    @test abs(b.u[2] - 1.6 * b.u[1]^2) < 1.0e-6
    # the run's own init_kwargs give the rule its algorithm
    r = rule_adapter(fr_dae(), Rodas5P(); initializealg = BrownFullBasicInit())
    @test SI.fork_rule(r).initializealg isa BrownFullBasicInit
end

@testset "SDE: every fork has its own recorded seed" begin
    prob = remake(TestModels.sde_prob(); seed = UInt64(9))
    a = rule_adapter(prob, SOSRI())
    advance!(a.integ, 1.0)
    pt = SI.fork_point(a)
    rule = SI.fork_rule(a)
    @test rule === SI.SDEForkRule()
    p1, p2 = SI.plan_fork(rule, a, pt), SI.plan_fork(rule, a, pt)
    @test p1.seed != p2.seed && p1.seed != 9
    @test p1.faithfulness.level === SI.SameDistribution
    b1, b2 = SI.execute_fork(rule, a, p1), SI.execute_fork(rule, a, p2)
    @test b1.sol.seed == p1.seed                                     # not the problem's seed again
    foreach(i -> advance!(i, 3.0), (b1, b2))
    @test b1.sol(3.0) != b2.sol(3.0)
    r1 = advance!(SI.execute_fork(rule, a, p1), 3.0)                 # the same plan replays
    @test r1.sol(3.0) == b1.sol(3.0)
    @test SI.plan_fork(rule, a, pt; seed = 4).seed == 4
    @test_throws ArgumentError SI.plan_fork(rule, a, pt; seed = 0)
end

@testset "jump: isolated copies with their own seed" begin
    birth = ConstantRateJump((u, p, t) -> p[1], integ -> (integ.u[1] += 1; nothing))
    death = ConstantRateJump((u, p, t) -> p[2] * u[1], integ -> (integ.u[1] -= 1; nothing))
    jprob = JumpProblem(DiscreteProblem([10], (0.0, 50.0), [5.0, 0.5]), Direct(), birth, death)
    a = rule_adapter(jprob, SSAStepper())
    @test SI.interpolation_kind(a) === :previous
    advance!(a.integ, 5.0)
    pt = SI.fork_point(a)
    rule = SI.fork_rule(a)
    @test rule === SI.JumpForkRule()
    plan = SI.plan_fork(rule, a, pt; edits = [Symbol("p[1]") => 50.0])
    @test plan.faithfulness.level === SI.SameDistribution
    path(integ) = [(CommonSolve.step!(integ); (integ.t, integ.u[1])) for _ in 1:40]
    alone = path(SI.execute_fork(rule, a, plan))
    # two forks alive at once do not disturb each other through shared jump state
    b, c = SI.execute_fork(rule, a, plan), SI.execute_fork(rule, a, SI.plan_fork(rule, a, pt))
    pb = Tuple{Float64, Int}[]
    for _ in 1:40
        append!(pb, [(CommonSolve.step!(b); (b.t, b.u[1]))])
        CommonSolve.step!(c)
    end
    @test pb == alone
    @test jprob.prob.p == [5.0, 0.5]

    # through the live controller
    v = inspect(jprob, SSAStepper())
    CommonSolve.step!(v.controller, 5)
    f = SI.fork!(v.controller; edits = [Symbol("p[1]") => 50.0])
    CommonSolve.step!(v.controller, 5)
    @test v.controller.status[] === :paused && SI.frame_count(f.adapter) == 6
    @test SI.item_faithfulness(f).level === SI.SameDistribution
    s = SI.export_item(v.state; plot = false)
    @test SI.script_lowers(s) && occursin("seed = 0x", s) && occursin("SSAStepper()", s)
    close(v)
end

struct FixedPoint end
CommonSolve.solve(prob::NonlinearProblem, alg::FixedPoint) =
    SciMLBase.build_solution(prob, alg, sqrt.(prob.p), zeros(length(prob.p)); retcode = SciMLBase.ReturnCode.Success)

@testset "nonlinear: a fork is a new solve" begin
    sol = CommonSolve.solve(NonlinearProblem((u, p) -> u .^ 2 .- p, [1.0], [4.0]), FixedPoint())
    a = SummaryRunAdapter(sol)
    rule = SI.fork_rule(a)
    @test rule === SI.ResolveRule()
    plan = SI.plan_fork(rule, a, SI.fork_point(a); edits = [Symbol("p[1]") => 9.0])
    s2 = SI.execute_fork(rule, a, plan)
    @test s2.u == [3.0] && sol.prob.p == [4.0]
    m = SummaryRunAdapter((; a = 1.0))
    @test SI.fork_rule(m) isa SI.NotForkable
    @test_throws ArgumentError SI.fork_point(m)
end

@testset "not forkable: a reason instead of a wrong fork" begin
    integ = init(TestModels.lv_prob(), Tsit5())
    bare = IntegratorAdapter(integ; alg = nothing)
    rule = SI.fork_rule(bare)
    @test rule isa SI.NotForkable && occursin("inspect(prob, alg)", rule.reason)
    @test !SI.can_fork(rule, bare, SI.fork_point(bare)).ok
    @test_throws ArgumentError SI.plan_fork(rule, bare, SI.fork_point(bare))
    @test SI.fork_rule_for_problem("something") isa SI.NotForkable
    @test SI.fork_rule(SolutionAdapter(TestModels.lv_sol())) isa SI.NotForkable
end

@testset "a saved jump process without its jumps" begin
    death = ConstantRateJump((u, p, t) -> p[1] * u[1], integ -> (integ.u[1] -= 1; nothing))
    jprob = JumpProblem(DiscreteProblem([20], (0.0, 5.0), [1.0]), Direct(), death)
    sol = solve(jprob, SSAStepper(); seed = 3)
    f = SI.item_faithfulness(inspect(sol).state.items[1])
    @test f.level === SI.NotReproducible && occursin("inspect(jump_prob, sol)", only(f.caveats))
    @test SI.item_faithfulness(inspect(jprob, sol).state.items[1]).level in (SI.Unverified, SI.SameDistribution)
end
