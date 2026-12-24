using Test
using SciMLInspector
using SciMLBase: SciMLBase, init
using CommonSolve: CommonSolve
using OrdinaryDiffEqTsit5: Tsit5
const SI = SciMLInspector
using .TestModels

names_of(a, kind) = [d.name for d in SI.inspectable_symbols(a) if d.kind === kind]
desc(a, nm) = only(filter(d -> d.name === nm, SI.inspectable_symbols(a)))

@testset "symbolic ODE solution" begin
    sol = TestModels.lv_sol()
    a = SolutionAdapter(sol)
    @test SI.frame_count(a) == length(sol.t)
    @test SI.run_times(a) == sol.t
    @test names_of(a, :state) == [:x, :y]
    # SymbolCache returns parameters in hash order; the catalog must follow parameter_index
    @test names_of(a, :parameter) == [:a, :b, :c, :d]
    @test names_of(a, :independent) == [:t]
    @test [d.name for d in SI.default_series(a)] == [:x, :y]
    for i in (1, 5, SI.frame_count(a))
        @test SI.evaluate_symbol(a, desc(a, :x), i) == sol[:x][i]
        @test SI.evaluate_symbol(a, desc(a, :t), i) == sol.t[i]
    end
    @test SI.evaluate_symbol(a, desc(a, :c), 3) == 3.0
    @test SI.symbol_series(a, desc(a, :y)) == sol[:y]
    @test all(d -> d.tunable, filter(d -> d.kind === :parameter, SI.inspectable_symbols(a)))
    @test [typeof(p) for p in SI.default_workspace(a).plots] == [PhaseSpec, TimeseriesSpec]
end

@testset "plain vector-parameter ODE" begin
    sol = SciMLBase.solve(TestModels.lv_plain_prob(), Tsit5())
    a = SolutionAdapter(sol)
    @test names_of(a, :state) == [Symbol("u[1]"), Symbol("u[2]")]
    @test names_of(a, :parameter) == [Symbol("p[1]"), Symbol("p[2]"), Symbol("p[3]"), Symbol("p[4]")]
    @test SI.evaluate_symbol(a, desc(a, Symbol("u[2]")), 4) == sol.u[4][2]
    @test SI.evaluate_symbol(a, desc(a, Symbol("p[3]")), 1) == 3.0
end

@testset "NamedTuple parameters" begin
    sol = SciMLBase.solve(TestModels.lv_nt_prob(), Tsit5())
    a = SolutionAdapter(sol)
    @test names_of(a, :parameter) == [:a, :b, :c, :d]
    @test desc(a, :b).key == SI.ParamKey(:field, :b)
    @test SI.evaluate_symbol(a, desc(a, :d), 1) == 1.0
end

@testset "field states" begin
    a1 = SolutionAdapter(TestModels.heat1_sol())
    @test SI.is_field(a1)
    @test names_of(a1, :field) == [:u]
    @test names_of(a1, :derived) == [:u_mean, :u_min, :u_max, :u_norm]
    @test length(names_of(a1, :element)) == 64
    @test SI.evaluate_symbol(a1, desc(a1, :u_max), 1) ≈ 1.0
    @test [typeof(p) for p in SI.default_workspace(a1).plots] == [KymographSpec, TimeseriesSpec]
    a2 = SolutionAdapter(TestModels.heat2_sol())
    @test size(SI.evaluate_symbol(a2, desc(a2, :u), 2)) == (24, 20)
    a3 = SolutionAdapter(TestModels.heat3_sol())
    @test ndims(SI.state_at(a3, 1)) == 3
end

@testset "SDE solution" begin
    sol = TestModels.sde_sol()
    a = SolutionAdapter(sol)
    @test names_of(a, :state) == [:x, :y]
    @test SI.frame_count(a) == length(sol.t)
end

@testset "scalar ODE uses the time-series canvas" begin
    sol = SciMLBase.solve(SciMLBase.ODEProblem((u, p, t) -> -p * u, 1.0, (0.0, 1.0), 2.0), Tsit5())
    a = SolutionAdapter(sol)
    @test names_of(a, :state) == [:u]
    @test names_of(a, :parameter) == [:p]
    @test [typeof(p) for p in SI.default_workspace(a).plots] == [TimeseriesSpec]
end

@testset "integrator adapter history and incremental series cache" begin
    integ = init(TestModels.lv_prob(), Tsit5())
    a = IntegratorAdapter(integ)
    @test SI.frame_count(a) == 1
    x = desc(a, :x)
    for _ in 1:20
        CommonSolve.step!(integ)
        SI.record!(a)
    end
    full() = [SI.evaluate_symbol(a, x, i) for i in eachindex(a.ts)]
    @test SI.symbol_series(a, x) == full()
    for _ in 1:5
        CommonSolve.step!(integ)
        SI.record!(a)
    end
    @test SI.symbol_series(a, x) == full()      # incremental append
    SI.truncate_history!(a, 10)
    for _ in 1:8
        CommonSolve.step!(integ)
        SI.record!(a)
    end
    @test length(a.ts) == 18
    @test SI.symbol_series(a, x) == full()      # epoch invalidation after truncation
    @test SI.evaluate_symbol(a, x, SI.frame_count(a)) == integ.u[1]
    @test a.trimmed === nothing
    short = IntegratorAdapter(init(TestModels.lv_prob(), Tsit5()); max_history = 5)
    for _ in 1:9
        CommonSolve.step!(short.integ)
        SI.record!(short)
    end
    @test SI.frame_count(short) == 5 && short.trimmed == short.ts[1] > 0
    @test SI.symbol_series(short, x) == [u[1] for u in short.us]      # epoch invalidation after trimming
end

@testset "summary adapter" begin
    a = SummaryRunAdapter((; alpha = 1.0, beta = -2.0))
    @test SI.frame_count(a) == 1
    @test SI.time_label(a) == ""
    @test [d.name for d in SI.inspectable_symbols(a)] == [:alpha, :beta]
    @test SI.evaluate_symbol(a, SI.inspectable_symbols(a)[2], 1) == -2.0
    @test [typeof(p) for p in SI.default_workspace(a).plots] == [SummarySpec]
    d = SummaryRunAdapter(Dict(:z => 3, :m => 1))
    @test [x.name for x in SI.inspectable_symbols(d)] == [:m, :z]
end

@testset "adapter-level expressions" begin
    a = SolutionAdapter(TestModels.lv_sol())
    c = compile_symbolic_expr(a, "x * y + a")
    @test SI.evaluate_expr(a, c, 3) ≈ a.sol[:x][3] * a.sol[:y][3] + 1.5
    f = SolutionAdapter(TestModels.heat2_sol())
    cf = compile_symbolic_expr(f, "u > u_mean")
    v = SI.evaluate_expr(f, cf, 2)
    @test v isa AbstractMatrix{Bool} && size(v) == (24, 20)
end

@testset "dense solutions are drawn through the interpolant" begin
    sol = TestModels.lv_sol()                     # adaptive Tsit5, dense output
    n = length(sol.t)
    v = inspect(sol)
    f = cv(v).box[].data
    @test length(f.line) > 10n                   # interpolated between the saved steps
    # every saved state is still a vertex of the drawn curve
    xs = Float32.(sol[:x]); ys = Float32.(sol[:y])
    verts = Set((p[1], p[2]) for p in f.line)
    @test all(i -> (xs[i], ys[i]) in verts, 1:n)
    # midpoints follow the interpolant, not the chord between saved points
    tm = [(sol.t[i] + sol.t[i + 1]) / 2 for i in 1:(n - 1)]
    um = sol(tm)
    chord = [(sol.u[i] .+ sol.u[i + 1]) ./ 2 for i in 1:(n - 1)]
    @test maximum(i -> maximum(abs.(um.u[i] .- chord[i])), 1:(n - 1)) > 0.05   # the fixture has coarse steps
    g = SI.dense_columns(v.state.adapter, cv(v).projection)
    @test g !== nothing && g.t[1] == sol.t[1] && g.t[end] == sol.t[end]
    j = findfirst(==(0.5), g.frac)
    @test g.cols[1][j] ≈ sol(g.t[j]; idxs = 1) rtol = 1.0e-10
    # the strip uses the same grid; the cursor marker sits on a saved frame
    @test length(cv(v, 2).box[].data.lines[1]) == length(g.t)
    cur = SI.current_frame(v.state)
    @test cv(v).marks.at[1] == SI.Makie.Point2f(xs[cur], ys[cur])
    close(v)

    # saveat (non-dense) and stochastic solutions keep their saved points
    for s in (TestModels.heat1_sol(), TestModels.sde_sol(), SciMLBase.solve(TestModels.lv_prob(), Tsit5(); saveat = 0.5))
        vs = inspect(s)
        @test SI.dense_columns(vs.state.adapter, filter(d -> d.kind in (:state, :observed, :derived), SI.inspectable_symbols(vs.state.adapter))[1:1]) === nothing
        close(vs)
    end
end
