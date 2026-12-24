# Forks, rewinds and edits for problem types whose restart needs more than (t, u, p):
# delay problems need their past, mass-matrix DAEs need consistent algebraic states.
using Test
using SciMLInspector
using SciMLBase: SciMLBase, DAEProblem, DDEProblem, ODEProblem, ODEFunction, remake, solve, init
using CommonSolve: CommonSolve
using DelayDiffEq: MethodOfSteps
using OrdinaryDiffEqBDF: DFBDF
using OrdinaryDiffEqTsit5: Tsit5
using OrdinaryDiffEqRosenbrock: Rodas5P
using OrdinaryDiffEqNonlinearSolve: BrownFullBasicInit
using .TestModels
const SI = SciMLInspector

# delayed logistic (Hutchinson): x' = r x (1 - x(t - τ)), x = 0.5 for t ≤ 0
hutch_hist(p, t; idxs = nothing) = idxs === nothing ? [0.5] : 0.5
hutch!(du, u, h, p, t) = (du[1] = p[1] * u[1] * (1 - h(p, t - p[2]; idxs = 1)); nothing)
hutch_prob() = DDEProblem(hutch!, [0.5], hutch_hist, (0.0, 12.0), [1.8, 1.0]; constant_lags = [1.0])
const DDE_ALG = MethodOfSteps(Tsit5())

function step_until!(ctrl, t)
    for _ in 1:100_000
        (SI.active_integ(ctrl).t >= t || ctrl.status[] === :finished) && break
        CommonSolve.step!(ctrl)
    end
    return SI.active_integ(ctrl)
end

@testset "DDE: live mode keeps dense history" begin
    v = inspect(hutch_prob(), DDE_ALG)
    integ = step_until!(v.controller, 2.0)
    @test integ.sol.dense
    @test length(integ.sol.t) > 2
    close(v)
end

@testset "DDE: fork continues from the parent's past" begin
    ref = solve(hutch_prob(), DDE_ALG; abstol = 1.0e-9, reltol = 1.0e-9)
    v = inspect(hutch_prob(), DDE_ALG)
    ctrl = v.controller
    step_until!(ctrl, 3.0)
    ck = SI.checkpoint!(ctrl)
    step_until!(ctrl, 6.0)
    SI.fork!(ctrl; point = ck)       # same parameters: B must retrace A
    @test SI.active_integ(ctrl).sol.prob.h isa SI.ForkHistory
    integ = step_until!(ctrl, 8.0)
    @test integ.u[1] ≈ ref(integ.t)[1] rtol = 2.0e-2
    # the old behaviour (history from prob.h) lands far away; keep the contrast explicit
    wrong = solve(remake(hutch_prob(); u0 = copy(ck.u), tspan = (ck.t, 12.0)), DDE_ALG; abstol = 1.0e-9, reltol = 1.0e-9)
    @test abs(integ.u[1] - wrong(integ.t)[1]) > 0.5
    @test SI.source_label(SI.provenance(SI.active_item(v.state)).source) == "forked from A at t = $(SI._fmt(ck.t)) · history from A"
    close(v)
end

@testset "DDE: a checkpoint keeps its past when the parent restarts" begin
    ref = solve(hutch_prob(), DDE_ALG; abstol = 1.0e-9, reltol = 1.0e-9)
    v = inspect(hutch_prob(), DDE_ALG)
    ctrl = v.controller
    step_until!(ctrl, 3.0)
    ck = SI.checkpoint!(ctrl)
    step_until!(ctrl, 4.0)
    SI.set_parameter!(ctrl, Symbol("p[1]"), 0.3)
    step_until!(ctrl, 7.0)                  # A now differs from what the checkpoint came from
    SI.fork!(ctrl; point = ck)
    integ = step_until!(ctrl, 8.0)
    @test integ.u[1] ≈ ref(integ.t)[1] rtol = 2.0e-2
    SI.steer!(ctrl, :A)
    SI.rewind!(ctrl)                        # and A returns to its own past
    @test v.state.active_item[] === :A && SI.active_integ(ctrl).t == ck.t
    @test isempty(SI.provenance(SI.active_item(v.state)).events)
    integ = step_until!(ctrl, 8.0)
    @test integ.u[1] ≈ ref(integ.t)[1] rtol = 2.0e-2
    close(v)
end

@testset "DDE: nested fork chains histories" begin
    v = inspect(hutch_prob(), DDE_ALG)
    ctrl = v.controller
    step_until!(ctrl, 3.0)
    SI.fork!(ctrl)                   # B from A at ~3
    step_until!(ctrl, 5.0)
    SI.fork!(ctrl)                   # C from B at ~5; C's past reaches into A
    c = step_until!(ctrl, 8.0)
    tc, uc = c.t, c.u[1]
    SI.steer!(ctrl, :B)              # continue B to the same time
    b = step_until!(ctrl, tc)
    @test b.sol(tc)[1] ≈ uc rtol = 2.0e-2
    close(v)
end

@testset "DDE: rewind restores the run's own past" begin
    ref = solve(hutch_prob(), DDE_ALG; abstol = 1.0e-9, reltol = 1.0e-9)
    v = inspect(hutch_prob(), DDE_ALG)
    ctrl = v.controller
    step_until!(ctrl, 3.0)
    ck = SI.checkpoint!(ctrl)
    step_until!(ctrl, 6.0)
    SI.rewind!(ctrl)
    @test SI.active_integ(ctrl).t == ck.t
    integ = step_until!(ctrl, 8.0)
    @test integ.u[1] ≈ ref(integ.t)[1] rtol = 2.0e-2
    close(v)
end

@testset "DDE: restart and rewind to the start use the history the run began with" begin
    ref = solve(remake(hutch_prob(); p = [1.2, 1.0]), DDE_ALG; abstol = 1.0e-9, reltol = 1.0e-9)
    v = inspect(hutch_prob(), DDE_ALG)
    ctrl = v.controller
    step_until!(ctrl, 5.0)
    SI.set_parameter!(ctrl, Symbol("p[1]"), 1.2)
    SI.restart!(ctrl)
    integ = step_until!(ctrl, 6.0)
    @test integ.u[1] ≈ ref(integ.t)[1] rtol = 2.0e-2
    SI.rewind!(ctrl)
    @test SI.active_integ(ctrl).t == 0.0 && SI.active_integ(ctrl).p[1] == 1.8
    b = SI.fork!(ctrl; edits = [Symbol("p[1]") => 1.2])      # from the start
    integ = step_until!(ctrl, 6.0)
    @test integ.u[1] ≈ ref(integ.t)[1] rtol = 2.0e-2
    @test occursin("history from A", SI.source_label(SI.provenance(b).source))
    close(v)
end

@testset "DDE: integrator without dense history refuses to fork" begin
    integ = init(hutch_prob(), DDE_ALG; save_everystep = false)
    v = inspect(integ)
    ctrl = v.controller
    step_until!(ctrl, 3.0)
    SI.checkpoint!(ctrl)
    err = try
        SI.fork!(ctrl)
        nothing
    catch e
        e
    end
    @test err isa ArgumentError
    @test occursin("save_everystep", sprint(showerror, err))
    @test length(v.state.items) == 1
    close(v)
end

# mass-matrix DAE with a parameter in the constraint: x' = -x + z, 0 = z - k x^2
function dae!(du, u, p, t)
    du[1] = -u[1] + u[2]
    du[2] = u[2] - p[1] * u[1]^2
    return nothing
end
dae_prob() = ODEProblem(ODEFunction(dae!; mass_matrix = [1.0 0.0; 0.0 0.0]), [0.8, 0.64], (0.0, 6.0), [1.0])
const PK = Symbol("p[1]")

@testset "DAE: an edit re-solves the algebraic states, also when the solver only checks" begin
    v = inspect(dae_prob(), Rodas5P())
    ctrl = v.controller
    step_until!(ctrl, 1.2)
    x = SI.active_integ(ctrl).u[1]
    SI.set_parameter!(ctrl, PK, 1.6)
    integ = SI.active_integ(ctrl)
    @test integ.p[1] == 1.6 && integ.u[1] ≈ x        # the differential state keeps its value
    @test abs(integ.u[2] - 1.6 * integ.u[1]^2) < 1.0e-8
    @test any(d -> d.label == "reinit", v.state.diagnostics[])
    integ = step_until!(ctrl, 2.0)
    @test ctrl.status[] in (:paused, :finished)
    @test abs(integ.u[2] - 1.6 * integ.u[1]^2) < 1.0e-6
    close(v)
end

@testset "DAE: a run that was asked to only check refuses such edits" begin
    v = inspect(dae_prob(), Rodas5P(); init_kwargs = (; initializealg = SciMLBase.CheckInit()))
    ctrl = v.controller
    step_until!(ctrl, 1.2)
    u = copy(SI.active_integ(ctrl).u)
    for edit in (() -> SI.set_parameter!(ctrl, PK, 1.6), () -> SI.fork!(ctrl; edits = [PK => 1.6]))
        err = try
            edit()
            nothing
        catch e
            e
        end
        @test err isa ArgumentError && occursin("BrownFullBasicInit", err.msg)
    end
    out = SI.run_tool!(ctrl, cv(v), SI.PerturbStateTool(), SI.Click(SI.NoSelection(), [0.9, 0.1]))
    @test !out.applied && occursin("rejected", out.message)
    integ = SI.active_integ(ctrl)
    @test length(v.state.items) == 1 && integ.p[1] == 1.0 && integ.u == u
    integ = step_until!(ctrl, 2.0)
    @test abs(integ.u[2] - integ.u[1]^2) < 1.0e-6
    close(v)
end

@testset "DAE: edit re-solves algebraic states with a repairing initialisation" begin
    v = inspect(dae_prob(), Rodas5P(); init_kwargs = (; initializealg = BrownFullBasicInit()))
    ctrl = v.controller
    step_until!(ctrl, 1.2)
    SI.set_parameter!(ctrl, PK, 1.6)
    integ = step_until!(ctrl, 2.0)
    @test ctrl.status[] in (:paused, :finished)
    @test abs(integ.u[2] - 1.6 * integ.u[1]^2) < 1.0e-6
    close(v)
end

@testset "DAE: fork with an edit" begin
    v = inspect(dae_prob(), Rodas5P())
    ctrl = v.controller
    step_until!(ctrl, 1.2)
    # the rule finds an initialisation that repairs
    b = SI.fork!(ctrl; edits = [PK => 1.6])
    @test only(SI.provenance(b).events) isa SI.Reinitialized
    integ = step_until!(ctrl, 2.0)
    @test abs(integ.u[2] - 1.6 * integ.u[1]^2) < 1.0e-6
    SI.steer!(ctrl, :A)
    # an initialisation chosen for this fork; the fork keeps it for later edits
    b = SI.fork!(ctrl; edits = [PK => 1.6], rule = SI.DAEForkRule(BrownFullBasicInit()))
    ev = only(SI.provenance(b).events)
    @test ev isa SI.Reinitialized && ev.max_change > 0.1
    @test any(d -> d.label == "reinit", v.state.diagnostics[])
    SI.set_parameter!(ctrl, PK, 1.5)
    integ = step_until!(ctrl, 2.0)
    @test abs(integ.u[2] - 1.5 * integ.u[1]^2) < 1.0e-6
    close(v)
end

@testset "DAE: fork and rewind keep consistency" begin
    v = inspect(dae_prob(), Rodas5P())
    ctrl = v.controller
    step_until!(ctrl, 1.2)
    ck = SI.checkpoint!(ctrl)
    step_until!(ctrl, 2.0)
    SI.fork!(ctrl; point = ck)
    b = step_until!(ctrl, 3.0)
    @test ctrl.status[] in (:paused, :finished)
    @test abs(b.u[2] - b.u[1]^2) < 1.0e-6
    SI.steer!(ctrl, :A)
    SI.rewind!(ctrl)
    a = step_until!(ctrl, 2.5)
    @test ctrl.status[] in (:paused, :finished)
    @test abs(a.u[2] - a.u[1]^2) < 1.0e-6
    close(v)
end

@testset "DAE: a moved state keeps the constraint" begin
    v = inspect(dae_prob(), Rodas5P())
    ctrl = v.controller
    step_until!(ctrl, 1.0)
    out = SI.run_tool!(ctrl, cv(v), SI.PerturbStateTool(), SI.Click(SI.NoSelection(), [0.9, 0.1]))
    # the differential state goes where the click was, the algebraic one follows from it
    @test out.applied && SI.active_integ(ctrl).u ≈ [0.9, 0.81]
    integ = step_until!(ctrl, 2.0)
    @test abs(integ.u[2] - integ.u[1]^2) < 1.0e-6
    close(v)
end

# x' = -p x, 0 = y - x, written as residuals: x = y = exp(-p t)
implicit_prob() = DAEProblem(
    (r, du, u, p, t) -> (r[1] = du[1] + p[1] * u[1]; r[2] = u[2] - u[1]; nothing),
    [-1.0, -1.0], [1.0, 1.0], (0.0, 2.0), [1.0]; differential_vars = [true, false]
)

@testset "fully implicit DAE: edit, fork, rewind" begin
    v = inspect(implicit_prob(), DFBDF(); init_kwargs = (; reltol = 1.0e-9, abstol = 1.0e-9))
    ctrl = v.controller
    step_until!(ctrl, 0.5)
    SI.checkpoint!(ctrl)
    t0 = SI.active_integ(ctrl).t
    SI.fork!(ctrl; edits = [PK => 2.0])
    integ = step_until!(ctrl, 1.5)
    @test integ.u ≈ fill(exp(-t0 - 2(integ.t - t0)), 2) rtol = 1.0e-6
    SI.steer!(ctrl, :A)
    integ = step_until!(ctrl, 1.5)
    @test integ.u ≈ fill(exp(-integ.t), 2) rtol = 1.0e-6          # the fork left its parent alone
    SI.rewind!(ctrl)
    SI.set_parameter!(ctrl, PK, 3.0)
    integ = step_until!(ctrl, 1.5)
    @test integ.u ≈ fill(exp(-t0 - 3(integ.t - t0)), 2) rtol = 1.0e-6
    close(v)
end
