# SciMLInspectorMTKExt (DESIGN.md §2, Milestone 2): parameter catalog, tunable metadata,
# descriptions, model equations, structural groups, and symbolic-map exports.
using Test
using SciMLInspector
using SciMLBase: SciMLBase, ODEProblem, solve
using OrdinaryDiffEqTsit5: Tsit5
using OrdinaryDiffEqRosenbrock: Rodas5P
using OrdinaryDiffEqNonlinearSolve: BrownFullBasicInit

isdefined(@__MODULE__, :run_script) || include(joinpath(@__DIR__, "export_sandbox.jl"))

isdefined(@__MODULE__, :MTKModels) || include(joinpath(@__DIR__, "mtk_models.jl"))
using .MTKModels: mtk_lv, mtk_nested, mtk_dae

@testset "extension loads" begin
    @test Base.get_extension(SciMLInspector, :SciMLInspectorMTKExt) !== nothing
end

sys = mtk_lv()
prob = ODEProblem(sys, [], (0.0, 10.0))
sol = solve(prob, Tsit5())
view_ = inspect(sol)
st = view_.state
cat_ = SciMLInspector.inspectable_symbols(st.adapter)
byname = Dict(d.name => d for d in cat_)

@testset "catalog: declared parameters only, metadata" begin
    params = [d for d in cat_ if d.kind === :parameter]
    @test Set(d.name for d in params) == Set([:α, :β, :γ, :δ])
    @test !any(d -> occursin("Initial", String(d.name)), cat_)
    @test byname[:α].tunable
    @test !byname[:δ].tunable
    @test byname[:α].description == "prey growth rate"
    @test byname[:x].description == "prey"
    @test byname[:γ].description == ""
    @test byname[:z].kind === :observed
    @test occursin("prey growth rate", SciMLInspector.symbol_tooltip(byname[:α]))
end

@testset "model equations" begin
    root = SciMLInspector.adapter_root(st.adapter)
    eqs = SciMLInspector.model_equations(root)
    @test length(eqs) == 3
    @test any(startswith("dx/dt ~"), eqs)
    @test any(startswith("dy/dt ~"), eqs)
    @test any(e -> startswith(e, "z ~") && endswith(e, "(observed)"), eqs)
    @test !any(e -> occursin("Differential", e) || occursin("(t)", e), eqs)
end

@testset "symbolic export executes (saved and live)" begin
    SciMLInspector.apply_expression!(st, "x * y + z")
    s = export_item(st; plot = false)
    @test occursin("sys.α => 1.5", s)
    @test occursin("sys.x => 1.0", s)
    @test occursin("bound to `sys`", s)
    m = run_script(s, prob; sys)
    @test m.sol[sys.x][end] ≈ sol[sys.x][end]
    @test m.derived[end] ≈ sol[sys.x][end] * sol[sys.y][end] + sol[sys.z][end]

    v = inspect(prob, Tsit5(); init_kwargs = (; abstol = 1.0e-9, reltol = 1.0e-9))
    pa = only(filter(d -> d.name === :α, SciMLInspector.inspectable_symbols(v.state.adapter)))
    pd = only(filter(d -> d.name === :δ, SciMLInspector.inspectable_symbols(v.state.adapter)))
    @test_throws Exception SciMLInspector.set_parameter!(v.controller, pd, 2.0)
    SciMLInspector.set_parameter!(v.controller, pa, 2.0)
    SciMLInspector.CommonSolve.step!(v.controller, 3)
    patch = export_parameter_patch(v.state)
    @test occursin("sys.α => 2.0", patch)
    @test !occursin("δ", patch)  # fixed parameters are not part of a steering patch
    # the patch is what `remake(prob; p = ...)` accepts
    pm = Module()
    Core.eval(pm, :(sys = $sys))
    pr2 = SciMLBase.remake(prob; p = Core.eval(pm, Meta.parse(patch)))
    @test pr2.ps[sys.α] == 2.0 && pr2.ps[sys.δ] == prob.ps[sys.δ]
    s2 = export_item(v.state; plot = false)
    @test occursin("sys.α => 2.0", s2)
    m2 = run_script(s2, prob; sys)
    @test m2.prob_export.ps[sys.α] == 2.0            # edited before the first step: part of the start
    integ = SciMLInspector.active_integ(v.controller)
    @test m2.sol(integ.t) ≈ integ.u rtol = 1.0e-7
    # an edit made later is replayed on the symbolic parameter
    SciMLInspector.set_parameter!(v.controller, pa, 1.2)
    SciMLInspector.CommonSolve.step!(v.controller, 6)
    s3 = export_item(v.state; plot = false)
    @test occursin("integrator.ps[sys.α] = 1.2", s3)
    m3 = run_script(s3, prob; sys)
    @test m3.sol(integ.t) ≈ integ.u rtol = 1.0e-7
    # a fork starts from the forked state, not from the model's initial values
    b = SciMLInspector.fork!(v.controller; edits = [:β => 0.5])
    @test b.adapter.integ.u == integ.u && b.adapter.integ.u != [1.0, 1.0]
    SciMLInspector.CommonSolve.step!(v.controller, 6)
    ib = b.adapter.integ
    m4 = run_script(export_item(v.state; plot = false), prob; sys)
    @test m4.sol(ib.t) ≈ ib.u rtol = 1.0e-7
    close(v)
end

@testset "fork rule: symbolic parameters and states, inputs untouched" begin
    SI = SciMLInspector
    integ = SciMLBase.init(prob, Tsit5())
    for _ in 1:5
        SI.CommonSolve.step!(integ)
    end
    a = IntegratorAdapter(integ; prob, alg = Tsit5())
    pt = SI.fork_point(a)
    rule = SI.fork_rule(a)
    @test rule === SI.ODEForkRule()
    plan = SI.plan_fork(rule, a, pt; edits = [:α => 2.0, :x => 0.7])
    b = SI.execute_fork(rule, a, plan)
    @test b.ps[sys.α] == 2.0 && b.ps[sys.β] == 1.0 && b[sys.x] == 0.7
    @test b[sys.y] == integ[sys.y] && b.t == integ.t
    @test integ.ps[sys.α] == 1.5 && prob.ps[sys.α] == 1.5
    @test_throws ArgumentError SI.plan_fork(rule, a, pt; edits = [:δ => 2.0])   # tunable = false
end

@testset "forks of a mass-matrix DAE keep the state; the constraint is re-solved" begin
    SI = SciMLInspector
    dsys = mtk_dae()
    dprob = ODEProblem(dsys, [], (0.0, 5.0); guesses = [dsys.z => 1.0])
    @test dprob.f.mass_matrix != SciMLBase.I
    v = inspect(dprob, Rodas5P(); init_kwargs = (; abstol = 1.0e-9, reltol = 1.0e-9))
    c = v.controller
    SI.CommonSolve.step!(c, 15)
    root = SI.active_integ(c)
    t0, x0, z0 = root.t, root[dsys.x], root[dsys.z]
    @test t0 > 0 && x0 < 0.99
    for how in ((;), (; rule = SI.DAEForkRule(BrownFullBasicInit())))
        SI.fork!(c; edits = [:k => 3.0], how...)
        f = SI.active_integ(c)
        @test f !== root
        @test f.t == t0
        @test f[dsys.x] ≈ x0
        @test f[dsys.z]^3 + f[dsys.z] ≈ 3x0 rtol = 1.0e-8
        @test root[dsys.z] == z0
        SI.steer!(c, :A)
    end
    close(v)
end

@testset "namespaced subsystems: groups and symbolic paths" begin
    nsys = mtk_nested()
    nprob = ODEProblem(nsys, [], (0.0, 2.0))
    nsol = solve(nprob, Tsit5())
    nview = inspect(nsol)
    nst = nview.state
    ps = Dict(d.name => d for d in SciMLInspector.inspectable_symbols(nst.adapter) if d.kind === :parameter)
    @test haskey(ps, Symbol("a₊k")) && haskey(ps, Symbol("b₊k")) && haskey(ps, :g)
    @test !ps[:c].tunable
    @test SciMLInspector.parameter_group(Symbol("a₊k")) == "a"
    @test SciMLInspector.parameter_group(:g) == ""
    @test ps[Symbol("a₊k")].description == "decay rate"
    s = export_item(nst; plot = false)
    @test occursin("sys.a.k => 0.5", s)
    m = run_script(s, nprob; sys = nsys)
    @test m.sol[nsys.w][end] ≈ nsol[nsys.w][end]
    close(nview)
end

close(view_)

@testset "an edit of a DAE goes on from the current state" begin
    # the model computes its own start values: solving those again would put the run back to t = 0
    v = inspect(ODEProblem(mtk_dae(), [], (0.0, 5.0)), Rodas5P(); init_kwargs = (; reltol = 1.0e-9, abstol = 1.0e-9))
    ctrl = v.controller
    at(t) = while SciMLInspector.active_integ(ctrl).t < t
        SciMLInspector.CommonSolve.step!(ctrl, 1)
    end
    at(1.0)
    before = copy(SciMLInspector.active_integ(ctrl).u)
    SciMLInspector.set_parameter!(ctrl, :a, 0.4)
    @test SciMLInspector.active_integ(ctrl).u ≈ before rtol = 1.0e-6
    at(2.0)
    @test maximum(abs, SciMLInspector.active_integ(ctrl).u .- before) < 0.5
    close(v)
end
