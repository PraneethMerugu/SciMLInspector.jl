using Test
using SciMLInspector
using SciMLBase: SciMLBase, ODEProblem, init, solve
using CommonSolve: CommonSolve
using OrdinaryDiffEqTsit5: Tsit5
using OrdinaryDiffEqRosenbrock: Rodas5P
const SI = SciMLInspector
using .TestModels

item(items, label) = only(filter(i -> i.label == label, items))
hasitem(items, label) = any(i -> i.label == label, items)

@testset "successful solution" begin
    a = SolutionAdapter(TestModels.lv_sol())
    d = domain_diagnostics(a, 1)
    @test item(d, "retcode").level === :ok
    @test item(d, "steps").level === :ok
    @test occursin("rejected", item(d, "steps").message)
    @test item(d, "NaN/Inf").level === :ok
    @test hasitem(d, "f evals")
end

@testset "blow-up is reported with a hint" begin
    sol = solve(ODEProblem((u, p, t) -> u^2, 1.0, (0.0, 2.0)), Tsit5())
    @test !SciMLBase.successful_retcode(sol)
    d = domain_diagnostics(SolutionAdapter(sol), 1)
    rc = item(d, "retcode")
    @test rc.level === :error
    @test occursin(string(Symbol(sol.retcode)), rc.message)
end

@testset "NaN scan" begin
    sol = solve(ODEProblem((u, p, t) -> t > 0.5 ? NaN * u : -u, 1.0, (0.0, 1.0)), Tsit5())
    a = SolutionAdapter(sol)
    nan = item(domain_diagnostics(a, 1), "NaN/Inf")
    if any(u -> !isfinite(u), sol.u)
        @test nan.level === :error
    else
        @test nan.level === :ok   # the solver stopped before saving a non-finite state
        @test item(domain_diagnostics(a, 1), "retcode").level === :error
    end
end

@testset "invariant drift" begin
    sol = solve(TestModels.oscillator_prob(), Tsit5(); abstol = 1.0e-10, reltol = 1.0e-10)
    good = SolutionAdapter(sol; invariants = ["k * q^2 + v^2"])
    dg = item(domain_diagnostics(good, length(sol.t)), "drift")
    @test dg.level === :ok
    bad = SolutionAdapter(sol; invariants = ["q"])
    @test item(domain_diagnostics(bad, length(sol.t) ÷ 3), "drift").level === :warn
    # at frame 1 the drift is zero by definition: the worst drift over the run still warns
    d1 = item(domain_diagnostics(bad, 1), "drift")
    @test d1.level === :warn
    @test occursin("drift 0.0 here", d1.message) && occursin(r"max [0-9.e+-]+ at t = ", d1.message)
    @test occursin("max", dg.message)
    broken = SolutionAdapter(sol; invariants = ["nope + 1"])
    @test occursin("Unknown name", item(domain_diagnostics(broken, 1), "drift").message)
end

@testset "rejection ratio warns about stiffness" begin
    out = SI.DiagnosticItem[]
    SI._stats_items!(out, (; naccept = 10, nreject = 10, nf = 100), nothing)
    st = item(out, "steps")
    @test st.level === :warn
    @test occursin("stiff", st.message)
end

@testset "live integrator diagnostics" begin
    integ = init(TestModels.lv_prob(), Tsit5())
    a = IntegratorAdapter(integ)
    CommonSolve.step!(integ)
    SI.record!(a)
    d = domain_diagnostics(a, SI.frame_count(a))
    @test occursin("dt = ", item(d, "step").message)
    @test occursin("+", item(d, "since mark").message)
    @test item(d, "NaN/Inf").level === :ok
end

@testset "DiagnosticItem validation" begin
    @test_throws ArgumentError DiagnosticItem(:fatal, "x", "y")
    s = SummaryRunAdapter((; a = NaN, b = 1.0))
    @test item(domain_diagnostics(s, 1), "NaN/Inf").level === :error
end

@testset "steps limited by stability" begin
    # one slow and one fast decaying state: almost no step is rejected, yet the fast rate sets the step
    stiff!(du, u, p, t) = (du[1] = -u[1]; du[2] = -p[1] * (u[2] - u[1]); nothing)
    prob = ODEProblem(stiff!, [1.0, 0.0], (0.0, 10.0), [1000.0])
    sol = solve(prob, Tsit5())
    d = domain_diagnostics(SolutionAdapter(sol), 1)
    @test item(d, "steps").level === :ok
    @test item(d, "stiffness").level === :warn
    # no hint for a solver that can take large steps, for steps set by accuracy, or where steps are unknown
    @test !hasitem(domain_diagnostics(SolutionAdapter(solve(prob, Rodas5P())), 1), "stiffness")
    @test !hasitem(domain_diagnostics(SolutionAdapter(solve(prob, Tsit5(); saveat = 0.01)), 1), "stiffness")
    for q in (TestModels.lorenz_prob(), SciMLBase.remake(TestModels.lv_prob(); tspan = (0.0, 200.0)), SciMLBase.remake(TestModels.oscillator_prob(); tspan = (0.0, 300.0))), tol in (1.0e-3, 1.0e-6)
        s = solve(q, Tsit5(); reltol = tol)
        @test length(s.t) > 50 && !hasitem(domain_diagnostics(SolutionAdapter(s), 1), "stiffness")
    end
    @test SI._fastest_rate(prob, [1.0, 1.0], [1000.0], 0.0) ≈ 1000 rtol = 1.0e-3
end

@testset "rejected steps: causes the solver can have" begin
    square = ODEProblem((du, u, p, t) -> (du[1] = (mod(t, 1) < 0.5 ? 50.0 : -50.0) - u[1]; nothing), [0.0], (0.0, 20.0))
    message(alg) = (st = item(domain_diagnostics(SolutionAdapter(solve(square, alg)), 1), "steps"); @test st.level === :warn; st.message)
    @test occursin("tstops", message(Tsit5())) && occursin("stiff solver", message(Tsit5()))
    @test occursin("tstops", message(Rodas5P())) && !occursin("stiff", message(Rodas5P()))
    @test SI._is_implicit(Rodas5P()) && !SI._is_implicit(Tsit5()) && !SI._is_implicit(nothing) && !SI._is_explicit(nothing)
    @test !occursin("stiff", SI._retcode_item(SciMLBase.ReturnCode.MaxIters, Rodas5P()).message) && occursin("stiff", SI._retcode_item(SciMLBase.ReturnCode.MaxIters).message)
end

@testset "invariants that start near zero" begin
    sol = solve(TestModels.oscillator_prob(), Tsit5(); abstol = 1.0e-10, reltol = 1.0e-10)
    drift(src, s = sol) = item(domain_diagnostics(SolutionAdapter(s; invariants = [src]), length(s.t)), "drift")
    e0 = SI.evaluate_expr(SolutionAdapter(sol), compile_symbolic_expr(SolutionAdapter(sol), "k * q^2 + v^2"), 1)
    d = drift("k * q^2 + v^2 - $e0")
    @test d.level === :ok && occursin("starts near 0", d.message) && occursin("largest term", d.message)
    @test drift("k * q^2 + v^2").level === :ok && occursin("rel. drift", drift("k * q^2 + v^2").message)
    @test drift("k * q^2 + v^2 - $e0 + 0.001 * t").level === :warn        # a real drift still warns
    @test drift("t").level === :warn                                      # from zero, and no sum
    @test drift("0 * q").level === :ok
end

@testset "step collapse" begin
    rober(tf) = ODEProblem((du, u, p, t) -> (du[1] = -0.04u[1] + 1.0e4u[2] * u[3]; du[2] = 0.04u[1] - 1.0e4u[2] * u[3] - 3.0e7u[2]^2; du[3] = 3.0e7u[2]^2; nothing), [1.0, 0, 0], (0.0, tf))
    sol = solve(rober(1.0e11), Rodas5P(); abstol = 1.0e-10, reltol = 1.0e-8)
    @test minimum(diff(sol.t)) < 1.0e-10 * 1.0e11 && !hasitem(domain_diagnostics(SolutionAdapter(sol), 1), "dt")
    for (f, tf) in (((u, p, t) -> u^2, 2.0), ((u, p, t) -> -u^2, -2.0))   # blows up at 1, and backwards at -1
        @test item(domain_diagnostics(SolutionAdapter(solve(ODEProblem(f, 1.0, (0.0, tf)), Tsit5())), 1), "dt").level === :warn
    end
    ts = [0.0, 1.0, 2.0, 2.0, 2.0 + 1.0e-12, 2.0 + 1.0e-11, 3.0]
    @test SI._collapsed_step(ts, 3.0) === nothing                         # the solver starts anew after an event
    @test SI._collapsed_step(ts[[1, 2, 3, 5, 7]], 3.0) ≈ 1.0e-12 rtol = 1.0e-3
    @test SI._collapsed_step(-ts[[1, 2, 3, 5, 7]], 3.0) ≈ 1.0e-12 rtol = 1.0e-3
    integ = init(rober(1.0e11), Rodas5P())
    a = IntegratorAdapter(integ)
    foreach(_ -> (CommonSolve.step!(integ); SI.record!(a)), 1:3)
    @test integ.dt < 10 && !hasitem(domain_diagnostics(a, 1), "dt")
end

@testset "times that plots cannot tell apart" begin
    late(t0) = domain_diagnostics(SolutionAdapter(solve(ODEProblem((u, p, t) -> -u, 1.0, (t0, t0 + 3)), Tsit5())), 1)
    @test item(late(1.0e8), "time axis").level === :warn && !hasitem(late(0.0), "time axis") && !hasitem(late(1.0e4), "time axis")
end
