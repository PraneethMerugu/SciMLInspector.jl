using Test
using SciMLInspector
using SciMLBase: SciMLBase, solve
using SymbolicIndexingInterface: SymbolCache
using CommonSolve: CommonSolve
using OrdinaryDiffEqTsit5: Tsit5
const SI = SciMLInspector
using .TestModels

isdefined(@__MODULE__, :run_script) || include(joinpath(@__DIR__, "export_sandbox.jl"))

@testset "every export lowers (plot and no-plot variants)" begin
    views = [
        inspect(TestModels.lv_sol()),
        inspect(solve(TestModels.lv_plain_prob(), Tsit5())),
        inspect(solve(TestModels.lv_nt_prob(), Tsit5())),
        inspect(TestModels.lorenz_sol()),
        inspect(TestModels.heat1_sol()),
        inspect(TestModels.heat2_sol()),
        inspect(TestModels.heat3_sol()),
        inspect(TestModels.sde_sol()),
        inspect(TestModels.lv_prob(), Tsit5()),
        inspect((; alpha = 1.0, beta = 2.0)),
    ]
    for v in views
        SI.apply_expression!(v.state, SI.is_field(v.state.adapter) ? "u > u_mean" : "1 + 1")
        for plot in (true, false)
            s = export_item(v.state; plot)
            @test SI.script_lowers(s)
        end
        p = export_parameter_patch(v.state)
        @test Meta.parse(p) isa Union{Expr, Symbol}
        close(v)
    end
    @test !SI.script_lowers("x = (1 + ")
end

@testset "exported scripts reproduce the run" begin
    v = inspect(TestModels.lv_sol())
    SI.go_to_frame!(v.state, 12)
    SI.apply_expression!(v.state, "x * y + a")
    m = run_script(export_item(v.state; plot = false), TestModels.lv_prob())
    @test SciMLBase.successful_retcode(m.sol)
    @test m.sol.u[1] == [1.0, 1.0]
    @test m.t_cursor == v.state.adapter.sol.t[12]
    @test m.derived ≈ m.sol[:x] .* m.sol[:y] .+ 1.5

    vp = inspect(solve(TestModels.lv_plain_prob(), Tsit5()))
    mp = run_script(export_item(vp.state; plot = false), TestModels.lv_plain_prob())
    @test mp.prob_export.p == TestModels.LV_P

    vn = inspect(solve(TestModels.lv_nt_prob(), Tsit5()))
    mn = run_script(export_item(vn.state; plot = false), TestModels.lv_nt_prob())
    @test mn.prob_export.p == (a = 1.5, b = 1.0, c = 3.0, d = 1.0)

    # live, no edits: the same solve
    lv = inspect(TestModels.lv_prob(), Tsit5())
    CommonSolve.step!(lv.controller, 8)
    integ = SI.active_integ(lv.controller)
    ml = run_script(export_item(lv.state; plot = false), TestModels.lv_prob())
    @test ml.sol.t[1] == 0.0 && ml.t_cursor == integ.t
    @test ml.sol(integ.t) ≈ integ.u rtol = 1.0e-10
    @test SciMLBase.successful_retcode(ml.sol)
    close(lv)

    vs = inspect(TestModels.sde_sol())
    ms = run_script(export_item(vs.state; plot = false), TestModels.sde_prob())
    @test SciMLBase.successful_retcode(ms.sol)
    @test occursin("using StochasticDiffEq", export_item(vs.state; plot = false))

    vf = inspect(TestModels.heat2_sol())
    mf = run_script(export_item(vf.state; plot = false), TestModels.heat2_prob())
    @test size(mf.u_cursor) == (24, 20)
end

@testset "exports carry the saving grid, seed and field reductions" begin
    # uniform saveat -> `saveat = Δt`; the re-run lands on the same times and values
    vf = inspect(TestModels.heat1_sol())
    s = export_item(vf.state; plot = false)
    @test occursin("saveat = 0.1", s)
    mf = run_script(s, TestModels.heat1_prob())
    @test mf.sol.t ≈ vf.state.adapter.sol.t
    @test mf.sol.u[end] ≈ vf.state.adapter.sol.u[end]
    close(vf)

    # irregular, non-dense saving -> the saved times themselves
    tsave = [0.0, 0.3, 1.7, 4.2, 10.0]
    si = solve(TestModels.lv_prob(), Tsit5(); saveat = tsave)
    vi = inspect(si)
    mi = run_script(export_item(vi.state; plot = false), TestModels.lv_prob())
    @test mi.sol.t == tsave
    @test mi.sol.u[end] ≈ si.u[end]
    close(vi)

    # dense adaptive solution: no saveat, the same solver reproduces the same steps
    vd = inspect(TestModels.lv_sol())
    sd = export_item(vd.state; plot = false)
    @test !occursin("saveat", sd)
    md = run_script(sd, TestModels.lv_prob())
    @test md.sol.t ≈ vd.state.adapter.sol.t
    close(vd)

    # stochastic: the seed the solve used is passed back to `solve`, so the path is reproduced
    ssol = TestModels.sde_sol()
    vs = inspect(ssol)
    ss = export_item(vs.state; plot = false)
    @test occursin("seed = ", ss)
    ms = run_script(ss, TestModels.sde_prob())
    @test ms.sol.t ≈ ssol.t
    @test ms.sol.u[end] ≈ ssol.u[end]
    close(vs)

    # field reductions are written as code over `sol.u`, not as `sol[:u_mean]`
    vh = inspect(TestModels.heat1_sol())
    SI.apply_expression!(vh.state, "2 * u_mean + u_max")
    sh = export_item(vh.state; plot = false)
    @test !occursin("sol[:u_", sh)
    mh = run_script(sh, TestModels.heat1_prob())
    um = [sum(u) / length(u) for u in mh.sol.u]
    @test mh.derived ≈ 2 .* um .+ maximum.(mh.sol.u)
    dd = filter(d -> d.kind === :derived, SI.inspectable_symbols(vh.state.adapter))
    for d in dd
        code = SI._series_code(d)
        @test code !== nothing
        @test Core.eval(mh, Meta.parse(code)) isa AbstractVector{<:Real}
    end
    close(vh)
end

@testset "parameter patches" begin
    v = inspect(TestModels.lv_sol())
    @test export_parameter_patch(v.state) == "(; a = 1.5, b = 1.0, c = 3.0, d = 1.0)"
    @test eval(Meta.parse(export_parameter_patch(v.state))) == (a = 1.5, b = 1.0, c = 3.0, d = 1.0)
    vp = inspect(solve(TestModels.lv_plain_prob(), Tsit5()))
    @test eval(Meta.parse(export_parameter_patch(vp.state))) == TestModels.LV_P
    # indexed (array-element) parameter names cannot be NamedTuple keys
    sys = SymbolCache([:x], [:a, Symbol("k[1]")], :t)
    prob = SciMLBase.ODEProblem(SciMLBase.ODEFunction((du, u, p, t) -> (du[1] = -p[1] * p[2] * u[1]); sys), [1.0], (0.0, 1.0), [2.0, 0.5])
    vi = inspect(solve(prob, Tsit5()))
    patch = export_parameter_patch(vi.state)
    @test startswith(patch, "(; a = 2.0)")
    @test occursin("k[1] = 0.5", patch)
    @test eval(Meta.parse(patch)) == (a = 2.0,)
    @test SI.script_lowers(export_item(vi.state))
end

@testset "summary export" begin
    v = inspect((; alpha = 1.0, beta = -2.0))
    s = export_item(v.state)
    @test occursin("metrics = (; alpha = 1.0, beta = -2.0)", s)
    m = Module()
    Base.include_string(m, export_item(v.state; plot = false))
    @test m.metrics == (alpha = 1.0, beta = -2.0)
end

@testset "solutions that hold only a part of the run" begin
    prob = TestModels.lv_plain_prob()
    full = solve(prob, Tsit5(); reltol = 1.0e-3)
    for kw in ((; save_idxs = [2]), (; save_start = false), (; saveat = [2.0, 5.0, 9.0]), (; save_idxs = [1], saveat = 0.5))
        sol = solve(prob, Tsit5(); kw...)
        v = inspect(sol)
        s = export_item(v.state; plot = false)
        @test SI.script_lowers(s) && occursin("solves from prob.u0", s)
        again = Base.invokelatest(getproperty, run_script(s, prob), :sol)
        @test again.t == sol.t && length(again.u[1]) == 2
        @test again.u[end] ≈ full(sol.t[end]) rtol = 1.0e-2
        @test SI.item_faithfulness(v.state.items[1]).level === SI.Unverified
        close(v)
    end
end

@testset "a run that saved its states in another order, or some of them" begin
    prob = SciMLBase.ODEProblem((du, u, p, t) -> (du[1] = -p[1] * u[1]; du[2] = u[1]; du[3] = -u[3]; nothing), [1.0, 2.0, 3.0], (0.0, 2.0), [0.5])
    full = solve(prob, Tsit5())
    for (idxs, plain) in (([3, 1, 2], full), ([3, 1], full))
        sol = solve(prob, Tsit5(); save_idxs = idxs)
        for kws in ((;), (; solve_kwargs = (; save_idxs = idxs)))      # found by the start values, or given
            v = inspect(sol; kws...)
            m = run_script(export_item(v.state; plot = false), prob)
            @test Base.invokelatest(getglobal, m, :sol).u[end] ≈ plain.u[end]
            # solved again: the script numbers the states as the problem does
            tr = SI.set_trial_value!(v.state, :A, only(d for d in SI.resolve_symbols(v.state.adapter) if d.name === Symbol("p[1]")), 0.7)
            wait(tr.resolver)
            @test tr.resolver.status[] === :done
            code = export_item(v.state)
            @test SI.script_lowers(code)
            m = run_script(export_item(v.state; plot = false), prob)
            @test Base.invokelatest(getglobal, m, :sol).u[end][idxs] == v.state.adapter.sol.u[end]
            close(v)
        end
    end
end
