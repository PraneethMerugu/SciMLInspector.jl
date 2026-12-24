# Exports of live items: the provenance chain replayed as code, compared with the live run.
using Test
using SciMLInspector
using DelayDiffEq: MethodOfSteps
using OrdinaryDiffEqNonlinearSolve: BrownFullBasicInit
using OrdinaryDiffEqRosenbrock: Rodas5P
using SciMLBase: SciMLBase, DDEProblem, DiscreteCallback, ODEFunction, ODEProblem, solve
using StochasticDiffEq: SOSRI
using CommonSolve: CommonSolve
using OrdinaryDiffEqTsit5: Tsit5
const SI = SciMLInspector
using .TestModels

isdefined(@__MODULE__, :run_script) || include(joinpath(@__DIR__, "export_sandbox.jl"))

# evaluated in the script's module, which also makes bindings the script just created visible
look(m, ex) = Core.eval(m, ex)

replays(v, prob; rtol = 1.0e-8, kw...) = begin
    s = export_item(v.state; plot = false)
    @test SI.script_lowers(s) && SI.script_lowers(export_item(v.state; plot = true))
    m = run_script(s, prob; kw...)
    integ = SI.active_integ(v.controller)
    @test isapprox(look(m, :(sol($(integ.t)))), integ.u; rtol)
    return s, m
end

@testset "edits made while steering are replayed" begin
    cases = (
        (TestModels.lv_prob, :b, "integrator.ps[:b] = 0.5"),
        (TestModels.lv_plain_prob, Symbol("p[2]"), "integrator.p[2] = 0.5"),
        (TestModels.lv_nt_prob, :b, "integrator.p = merge(integrator.p, (; b = 0.5))"),
    )
    for (mk, name, code) in cases
        v = inspect(mk(), Tsit5(); init_kwargs = (; abstol = 1.0e-8, reltol = 1.0e-8))
        ctrl = v.controller
        SI.set_parameter!(ctrl, name, 0.8)                     # before the first step: part of the start
        CommonSolve.step!(ctrl, 9)
        SI.set_parameter!(ctrl, name, 0.5)
        CommonSolve.step!(ctrl, 5)
        SI.run_tool!(ctrl, cv(v), SI.PerturbStateTool(), SI.Click(SI.NoSelection(), [2.0, 0.5]))
        CommonSolve.step!(ctrl, 6)
        prob = mk()
        s, m = replays(v, prob)
        @test occursin(code, s) && occursin("abstol = 1.0e-8", s) && occursin("Exact", s)
        @test count("integrator.t ==", s) == 2
        @test prob.p == mk().p                                  # the script does not change `prob`
        close(v)
    end
end

@testset "an expression reads the parameter value that held at each time" begin
    for mk in (TestModels.lv_prob, TestModels.lv_plain_prob)
        v = inspect(mk(), Tsit5())
        nm, ex = mk === TestModels.lv_prob ? (:b, "x * b") : (Symbol("p[2]"), "u[1] * p[2]")
        CommonSolve.step!(v.controller, 6)
        t_edit = SI.active_integ(v.controller).t
        SI.set_parameter!(v.controller, nm, 0.25)
        CommonSolve.step!(v.controller, 6)
        SI.apply_expression!(v.state, ex)
        _, m = replays(v, mk())
        ts, x, y = look(m, :(sol.t)), look(m, :(getindex.(sol.u, 1))), look(m, :derived)
        i, j = findlast(<(t_edit), ts), findlast(==(t_edit), ts)
        @test y[i] ≈ x[i] && y[j] ≈ 0.25 * x[j] && y[end] ≈ 0.25 * x[end]
        close(v)
    end
end

@testset "restart from a clicked state, and field pulses" begin
    v = inspect(TestModels.lv_prob(), Tsit5())
    CommonSolve.step!(v.controller, 5)
    SI.set_parameter!(v.controller, :b, 0.5)
    SI.run_tool!(v.controller, cv(v), SI.SetInitialConditionTool(), SI.Click(SI.NoSelection(), [0.7, 0.9]))
    CommonSolve.step!(v.controller, 7)
    s, m = replays(v, TestModels.lv_prob())
    @test look(m, :(sol.u[1])) == [0.7, 0.9] && look(m, :(prob_export.ps[:b])) == 0.5 && !occursin("DiscreteCallback", s)
    close(v)

    f = inspect(TestModels.heat2_prob(), Tsit5())               # 480 sites: not inlined
    pulse!() = SI.run_tool!(f.controller, cv(f), SI.PulseSiteTool(), SI.Click(SI.SiteSelection(:A, (3, 4)), [3.0, 4.0]))
    pulse!()                                                    # folded into the start: other first step size
    CommonSolve.step!(f.controller, 3)
    pulse!()
    CommonSolve.step!(f.controller, 2)
    s, _ = replays(f, TestModels.heat2_prob(); rtol = 1.0e-5)
    @test occursin("u0_A = copy(prob.u0)", s) && occursin("integrator.u[75] = ", s) && length(s) < 4000
    SI.fork!(f.controller; edits = [Symbol("p[1]") => 0.4], point = SI.fork_point(f.state.adapter; id = :A, provenance = SI.provenance(SI.active_item(f.state))))
    CommonSolve.step!(f.controller, 3)
    s, _ = replays(f, TestModels.heat2_prob(); rtol = 1.0e-5)
    @test occursin("copy(sol_A.u[end])", s) && length(s) < 5000
    close(f)
end

@testset "stops that the problem brings are kept next to those of the edits" begin
    dose = DiscreteCallback((u, t, i) -> t in (2.0, 4.0, 6.0, 8.0), i -> (i.u[1] += 1.0))
    prob = ODEProblem((du, u, p, t) -> (du[1] = -p[1] * u[1]; nothing), [1.0], (0.0, 10.0), [0.5]; callback = dose, tstops = [2.0, 4.0, 6.0, 8.0])
    v = inspect(prob, Tsit5())
    CommonSolve.step!(v.controller, 5)
    SI.set_parameter!(v.controller, Symbol("p[1]"), 0.7)
    while SI.run_times(v.state.adapter)[end] < 10
        CommonSolve.step!(v.controller, 1)
    end
    s, _ = replays(v, prob)
    @test occursin("tstops = vcat(prob_export.kwargs[:tstops], edit_times_A)", s) && occursin("Exact", s)
    close(v)
end

@testset "a fork is exported with its ancestors, frozen at the fork" begin
    v = inspect(TestModels.lv_prob(), Tsit5(); init_kwargs = (; abstol = 1.0e-8, reltol = 1.0e-8))
    ctrl = v.controller
    CommonSolve.step!(ctrl, 10)
    SI.set_parameter!(ctrl, :a, 1.8)
    CommonSolve.step!(ctrl, 10)
    SI.fork!(ctrl; edits = [:b => 0.6, :y => 1.5])
    CommonSolve.step!(ctrl, 10)
    SI.set_parameter!(ctrl, :c, 2.0)
    CommonSolve.step!(ctrl, 10)
    SI.fork!(ctrl; edits = [:d => 0.7])
    CommonSolve.step!(ctrl, 12)
    # what A and B do afterwards does not change where C came from
    for id in (:A, :B)
        SI.steer!(ctrl, id)
        SI.set_parameter!(ctrl, :a, 0.1)
        CommonSolve.step!(ctrl, 5)
    end
    SI.steer!(ctrl, :C)
    s, m = replays(v, TestModels.lv_prob())
    @test findfirst("sol_A = ", s) < findfirst("sol_B = ", s) < findfirst("\nsol = ", s)
    @test count("solve(", s) == 3 && !occursin("0.1", replace(s, r"#.*" => ""))
    @test look(m, :(sol.t[1])) == SI.provenance(SI.active_item(v.state)).start.t
    @test export_item(v.state, :A; plot = false) != s
    close(v)
end

exp_hist(p, t; idxs = nothing) = idxs === nothing ? [0.5] : 0.5
exp_hutch!(du, u, h, p, t) = (du[1] = p[1] * u[1] * (1 - h(p, t - p[2]; idxs = 1)); nothing)

@testset "delay problems: the chain carries the history" begin
    mk() = DDEProblem(exp_hutch!, [0.5], exp_hist, (0.0, 12.0), [1.8, 1.0]; constant_lags = [1.0])
    v = inspect(mk(), MethodOfSteps(Tsit5()))
    ctrl = v.controller
    until(t) = (while SI.active_integ(ctrl).t < t; CommonSolve.step!(ctrl); end)
    until(2.0)
    SI.set_parameter!(ctrl, Symbol("p[1]"), 1.6)
    until(3.0)
    SI.fork!(ctrl; edits = [Symbol("p[1]") => 2.0])
    until(3.5)
    SI.fork!(ctrl; edits = [Symbol("p[1]") => 1.4])            # its past reaches through B into A
    until(6.0)
    s, _ = replays(v, mk(); rtol = 1.0e-6)
    @test occursin("MethodOfSteps(Tsit5())", s) && occursin("using DelayDiffEq", s) && occursin("h = h_C", s)
    @test !occursin("is not reproduced", s)
    close(v)
end

@testset "DAE: the initialisation is part of the script" begin
    f! = (du, u, p, t) -> (du[1] = -u[1] + u[2]; du[2] = u[2] - p[1] * u[1]^2; nothing)
    mk() = ODEProblem(ODEFunction(f!; mass_matrix = [1.0 0.0; 0.0 0.0]), [0.8, 0.64], (0.0, 6.0), [1.0])
    v = inspect(mk(), Rodas5P(); init_kwargs = (; initializealg = BrownFullBasicInit()))
    ctrl = v.controller
    until(t) = (while SI.active_integ(ctrl).t < t; CommonSolve.step!(ctrl); end)
    until(1.2)
    SI.set_parameter!(ctrl, Symbol("p[1]"), 1.3)
    until(2.0)
    SI.fork!(ctrl; edits = [Symbol("p[1]") => 1.6])
    until(3.0)
    s, m = replays(v, mk(); rtol = 1.0e-6)
    @test occursin("using OrdinaryDiffEqNonlinearSolve: BrownFullBasicInit", s) && occursin("initializealg = BrownFullBasicInit()", s)
    close(v)
end

@testset "stochastic items: recorded seed and start state" begin
    v = inspect(TestModels.sde_prob(), SOSRI())
    CommonSolve.step!(v.controller, 40)
    s, _ = replays(v, TestModels.sde_prob())
    @test occursin("run: Exact", s) && occursin("seed = 0x", s)
    b = SI.fork!(v.controller; edits = [:b => 0.5])
    s = export_item(v.state; plot = false)
    @test occursin("run: Same distribution", s)
    m = run_script(s, TestModels.sde_prob())
    @test look(m, :(sol.u[1])) == b.provenance.start.u && look(m, :(prob_export.ps[:b])) == 0.5
    close(v)
end

struct MysteryEvent <: SI.AbstractProvenanceEvent
    t::Float64
end

@testset "what cannot be written as code is said, not hidden" begin
    v = inspect(TestModels.lv_prob(), Tsit5(); init_kwargs = (; callback = DiscreteCallback((u, t, i) -> false, i -> nothing)))
    s = export_item(v.state; plot = false)
    @test occursin("Exact", s) && occursin("options.callback", s)
    @test any(contains("`options`"), SI.item_faithfulness(SI.active_item(v.state)).caveats)
    close(v)

    # an event type without an exporter: the script starts right after it
    w = inspect(TestModels.lv_prob(), Tsit5())
    ctrl = w.controller
    CommonSolve.step!(ctrl, 6)
    it = SI.active_item(w.state)
    t = SI.active_integ(ctrl).t
    SI.log_event!(it.provenance, MysteryEvent(t))
    CommonSolve.step!(ctrl, 3)
    SI.set_parameter!(ctrl, :b, 0.5)
    CommonSolve.step!(ctrl, 5)
    s, m = replays(w, TestModels.lv_prob(); rtol = 1.0e-3)
    @test look(m, :(sol.t[1])) == t && occursin("From t = $(SI._fmt(t))", s)
    b = SI.fork!(ctrl)
    @test SI.item_faithfulness(b).from_t == b.provenance.start.t
    CommonSolve.step!(ctrl, 5)
    _, m = replays(w, TestModels.lv_prob(); rtol = 1.0e-3)
    @test look(m, :(sol.t[1])) == b.provenance.start.t
    close(w)
end
