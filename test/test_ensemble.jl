using Test
using Random: Random
using SciMLInspector
using SciMLBase: SciMLBase, ODEProblem, EnsembleProblem, EnsembleSerial, remake, solve
using OrdinaryDiffEqTsit5: Tsit5
using JumpProcesses: JumpProblem, ConstantRateJump, Direct, SSAStepper
using Observables: Observable
using Logging: with_logger, NullLogger
const SI = SciMLInspector
using .TestModels

isdefined(@__MODULE__, :run_script) || include(joinpath(@__DIR__, "export_sandbox.jl"))

@testset "EnsembleAdapter: sweep axes, conditions, grid" begin
    ens = TestModels.lv_sweep_ens()
    a = SI.ensemble_adapter(ens)
    @test SI.member_count(a) == 12
    @test [ax.name for ax in a.axes] == [:a, :d]
    @test a.axes[1].values == [TestModels.SWEEP_A[mod1(i, 4)] for i in 1:12]
    @test a.axes[2].values == [TestModels.SWEEP_D[cld(i, 4)] for i in 1:12]
    @test length(a.conditions) == 12
    @test all(a.ok)
    @test a.shared_grid && a.times == ens.u[1].t
    @test isempty(a.notes)
    @test !a.summary

    # replicates: 3 conditions x 4 noise realizations
    s = SI.ensemble_adapter(TestModels.sde_rep_ens())
    @test [ax.name for ax in s.axes] == [:a]
    @test length(s.conditions) == 3
    @test all(cg -> length(cg.members) == 4, s.conditions)
    @test s.member_condition == [cld(i, 4) for i in 1:12]
end

@testset "EnsembleAdapter: resampling onto a common grid" begin
    @test SI._interp_linear([0.0, 1.0, 3.0], [0.0, 2.0, 6.0], [0.0, 0.5, 2.0, 3.0, 4.0])[1:4] == [0.0, 1.0, 4.0, 6.0]
    @test isnan(SI._interp_linear([0.0, 1.0], [0.0, 1.0], [2.0])[1])
    ens = TestModels.lv_sweep_ens_adaptive()
    a = SI.ensemble_adapter(ens)
    @test !a.shared_grid
    @test length(a.times) == SI.ENSEMBLE_GRID_POINTS
    @test any(n -> occursin("interpolated", n), a.notes)
    x = only(filter(d -> d.name === :x, SI.inspectable_symbols(a)))
    M = SI.member_value_matrix(a, x)
    @test size(M) == (12, SI.ENSEMBLE_GRID_POINTS)
    for i in (1, 7)
        sol = ens.u[i]
        @test M[i, :] ≈ [sol(t; idxs = :x) for t in a.times]      # the solver's interpolant
        # endpoints are saved points: exact
        @test M[i, 1] == sol[:x][1]
        @test M[i, end] == sol[:x][end]
    end
    # cache returns the identical matrix
    @test SI.member_value_matrix(a, x) === M
end

@testset "between its saved times a member has the values it had" begin
    # a jump process holds its value: no fractions of counts
    jump = ConstantRateJump((u, p, t) -> p[1] * u[1], i -> (i.u[1] -= 1))
    jp = JumpProblem(SciMLBase.DiscreteProblem([10], (0.0, 10.0), [0.1]), Direct(), jump)
    Random.seed!(3)
    ens = solve(EnsembleProblem(jp), SSAStepper(), EnsembleSerial(); trajectories = 6)
    v = inspect(ens; plots = [TimeseriesSpec()])
    a = v.state.adapter
    d = only(filter(q -> q.kind === :state, a.catalog))
    M = SI.member_value_matrix(a, d)
    @test !a.shared_grid && M == [s(t)[1] for s in ens.u, t in a.times]
    @test any(n -> occursin("holding the last saved value", n), a.notes)
    @test SI.member_expr_matrix(a, SI.compile_symbolic_expr(a, "t * u[1]")) ≈ M .* a.times'
    # and is drawn as stairs: every line is level or upright
    SI.select!(pl(v), SI.MemberSelection(:ens, 2))
    line = cv(v).fig.plots[:selected][1][]
    @test length(line) > 5 && all(((p, q),) -> p[1] == q[1] || p[2] == q[2], zip(line, line[2:end]))
    close(v)

    # an expression of a dense member goes through its interpolant, an event keeps the value after it
    ens = TestModels.lv_sweep_ens_adaptive()
    a = SI.ensemble_adapter(ens)
    @test SI.member_expr_matrix(a, SI.compile_symbolic_expr(a, "x * y + a"))[3, :] ≈ [prod(ens.u[3](t)) + ens.u[3].prob.p[1] for t in a.times]
    # the largest value is one the solver saved, not one of the grid
    x = only(filter(d -> d.name === :x, a.catalog))
    @test SI.member_metric(a, x, :max, 1) == [maximum(s[:x]) for s in ens.u]
    @test SI.member_metric(a, SI.compile_symbolic_expr(a, "2x"), :min, 1) == [2minimum(s[:x]) for s in ens.u]
end

@testset "a mean ends where its first member ends" begin
    prob = ODEProblem((du, u, p, t) -> (du .= 0), [1.0], (0.0, 2.0))
    ends(m, b) = SciMLBase.build_solution(prob, Tsit5(), [0.0, 1.0, b], [[1.0], [m], [m]]; retcode = SciMLBase.ReturnCode.Success)
    v = inspect([ends(0.0, 1.5), ends(10.0, 2.0)]; plots = [TimeseriesSpec(), DistributionSpec(; reduce = :cursor)])
    a = v.state.adapter
    M = SI.member_value_matrix(a, only(filter(q -> q.kind === :state, a.catalog)))
    g = SI._group_curve(M, 1:2)
    late = a.times .> 1.5
    @test g.n == 2 && !g.whole && all(isnan, g.mean[late]) && all(isnan, g.std[late])
    @test g.mean[146] == 5 && g.std[146] ≈ sqrt(50)
    @test isnan(SI._nanstd([3.0])) && isnan(SI._nanstd([NaN, 3.0]))
    SI.select!(pl(v), SI.MemberSelection(:ens, 1))
    @test occursin("(n=2, all of them only for t = 0.0 to 1.5)", cv(v).fig.blocks[1].title[])
    @test maximum(first, filter(p -> !isnan(p[2]), cv(v).fig.plots[:mean][1][])) == 1.5f0
    # the distribution at a time with one member left makes no claim about the spread
    SI.set_cursor!(pl(v), SI.cursor_for(a, 1.8))
    @test occursin("no mean ± std", v.state.plots[2].canvas.fig.blocks[1].title[])
    close(v)
end

@testset "fields that start differently are not replicates" begin
    starts(prob, ctx) = remake(prob; u0 = prob.u0 .* cld(ctx.sim_id, 2))
    ens = solve(EnsembleProblem(TestModels.heat2_prob(); prob_func = starts), Tsit5(), EnsembleSerial(); trajectories = 4, saveat = 0.5)
    v = inspect(ens)
    a = v.state.adapter
    @test [c.members for c in a.conditions] == [[1, 2], [3, 4]] && a.conditions[2].label == "start state #2"
    @test any(d -> d.message == "2 different start states", SI.sciml_diagnostics(a, 1))
    SI.select!(v.state, SI.MemberSelection(:ens, 3))
    s = export_item(v.state; plot = false)
    @test occursin("# Reproduces the inspected run: Not reproducible", s) && occursin("Expects the problem of member #3", s)
    m = run_script(s, ens.u[3].prob)
    @test m.sol.u[end] ≈ ens.u[3].u[end]
    close(v)
    # replicates share the start of the base problem
    same = solve(EnsembleProblem(TestModels.heat2_prob()), Tsit5(), EnsembleSerial(); trajectories = 2, saveat = 0.5)
    v = inspect(same)
    @test isempty(v.state.adapter.axes) && !occursin("Not reproducible", export_item(v.state; plot = false))
    close(v)
end

@testset "parameters that callbacks change" begin
    double = SciMLBase.ContinuousCallback((u, t, i) -> u[1] - 0.5, i -> (i.p[1] *= 2))
    prob = ODEProblem((du, u, p, t) -> (du[1] = -p[1] * u[1]; nothing), [1.0], (0.0, 3.0), [1.0]; callback = double)
    ep = EnsembleProblem(prob; prob_func = (q, ctx) -> remake(q; p = [Float64(ctx.sim_id)]))
    ens = solve(ep, Tsit5(), EnsembleSerial(); trajectories = 3, saveat = 0.1)
    warned(a) = any(n -> occursin("a callback may have changed", n), a.notes)
    a = SI.ensemble_adapter(ens)
    @test only(a.axes).values == [2, 4, 6] && warned(a)          # the solutions know no better
    b = SI.ensemble_adapter(ep, ens)
    @test only(b.axes).values == [1, 2, 3] && !warned(b) && any(n -> occursin("calling prob_func again", n), b.notes)
    c = SI.ensemble_adapter(ens; probs = [remake(prob; p = [Float64(k)]) for k in 1:3])
    @test only(c.axes).values == [1, 2, 3] && !warned(c)
    @test isempty(SI.ensemble_adapter(EnsembleProblem(TestModels.lv_prob(); prob_func = TestModels.lv_sweep_prob_func), TestModels.lv_sweep_ens()).notes)
end

@testset "member metrics and reducers" begin
    ens = TestModels.lv_sweep_ens()
    a = SI.ensemble_adapter(ens)
    x = only(filter(d -> d.name === :x, SI.inspectable_symbols(a)))
    fin = SI.member_metric(a, x, :final, 1)
    @test fin == [ens.u[i][:x][end] for i in 1:12]
    @test SI.member_metric(a, x, :max, 1) ≈ [maximum(ens.u[i][:x]) for i in 1:12]
    @test SI.member_metric(a, x, :mean, 1) ≈ [sum(ens.u[i][:x]) / length(ens.u[i].t) for i in 1:12]
    @test SI.member_metric(a, x, :cursor, 11) == [ens.u[i][:x][11] for i in 1:12]
    pa = only(filter(d -> d.name === :a, SI.inspectable_symbols(a)))
    @test SI.member_metric(a, pa, :final, 1) == a.axes[1].values
    @test SI.member_metric(a, :retcode_ok, :final, 1) == ones(12)
    c = SI.compile_symbolic_expr(a, "x * y")
    @test SI.member_metric(a, c, :final, 1) ≈ [ens.u[i][:x][end] * ens.u[i][:y][end] for i in 1:12]
    # the ensemble-level readout gives one value per member
    @test SI.evaluate_expr(a, c, 1) ≈ [ens.u[i][:x][1] * ens.u[i][:y][1] for i in 1:12]
    @test_throws SI.SafeExprError SI.member_metric(SI.ensemble_adapter(TestModels.heat1_ens()), SI.compile_symbolic_expr(SI.ensemble_adapter(TestModels.heat1_ens()), "u .* 2"), :final, 1)
end

@testset "scalar-summary ensembles" begin
    ep = TestModels.lv_summary_ensprob()
    ens = TestModels.lv_summary_ens()
    v = inspect(ep, ens)
    a = v.state.adapter
    @test a isa EnsembleAdapter && a.summary
    @test [ax.name for ax in a.axes] == [:a, :d]      # from reconstructed problems
    @test any(n -> occursin("prob_func", n), a.notes)
    @test SI.frame_count(a) == 1 && SI.time_label(a) == ""
    @test SI.workspace_spec(v.state).plots == [ParameterMapSpec(; metric = SI.metric_name(cv(v).metric))]
    # no time axis: what needs trajectories says so
    @test [S for S in SI.plot_kinds(a) if SI.plot_availability(S, a).ok] == [ParameterMapSpec, DistributionSpec, CompareSpec]
    @test occursin("needs trajectories", SI.plot_availability(TimeseriesSpec, a).reason)
    @test_throws ArgumentError SI.add_plot!(v.state, ThumbnailSpec())
    SI.add_plot!(v.state, CompareSpec())
    @test cv(v, 2).kind === :summary && !SI.uses_cursor(cv(v, 2)) && isempty(pl(v, 2).message[])
    xm = only(filter(d -> d.name === :x_max, SI.inspectable_symbols(a)))
    @test SI.member_metric(a, xm, :final, 1) == [ens.u[i].x_max for i in 1:12]
    s = export_item(v.state)
    @test SI.script_lowers(s) && occursin("metrics_A", s) && occursin("conditions = [", s)
    close(v)
end

# the parameter map, its time plot, and the other three kinds
all_plots(ens) = inspect(ens; plots = [ParameterMapSpec(), DistributionSpec(), CompareSpec(), ThumbnailSpec()])

@testset "ensemble plots share the selection" begin
    ens = TestModels.lv_sweep_ens()
    v = all_plots(ens)
    st, a = v.state, v.state.adapter
    map_, dist, cmp, thumbs = (cv(v, k) for k in 1:4)
    @test all(ps -> isempty(ps.message[]) && !isempty(ps.canvas.fig.blocks), st.plots)
    # invariant 4: polymorphic colorbar attributes
    @test map_.fig.cb_limits isa Observable{Any} && map_.fig.cb_ticks isa Observable{Any} && dist.fig.xticks isa Observable{Any}
    @test st.selection[] == SI.MemberSelection(:ens, 1) && (cmp.a, cmp.b) == (1, 2)
    for ps in (pl(v, 1), pl(v, 3))
        SI.set_plot_option!(ps; metric = :x, reduce = :final)
    end
    SI.select!(st, SI.MemberSelection(:ens, 3))
    SI.select!(st, SI.MemberSelection(:ens, 7))
    @test (cmp.a, cmp.b) == (7, 3)                              # against the previous selection
    dx = ens.u[3][:x][end] - ens.u[7][:x][end]
    @test startswith(cmp.headline[], "#3 minus #7 · ") && occursin(SI._fmt(dx), cmp.headline[])
    ring(c) = only(c.fig.plots[:selected][1][])
    @test ring(map_) == SI.Makie.Point2f(map_.points[7]...) && ring(dist) == SI.Makie.Point2f(dist.points[7]...)
    # diagnostics include those of the selected member
    @test any(d -> startswith(d.label, "#7"), st.diagnostics[]) && any(d -> d.label == "sweep", st.diagnostics[])
    # a click on member 5 in the map selects it in every plot
    SI.handle_click!(pl(v), collect(map_.points[5]))
    @test st.selection[] == SI.MemberSelection(:ens, 5) && (cmp.a, cmp.b) == (5, 7)
    @test occursin("member #5", st.selection_text[]) && occursin(SI._fmt(ens.u[5][:x][end]), st.selection_text[])
    # a click on a thumbnail selects the condition, shown by its first successful member
    x0, y0 = SI._cell_origin(2, thumbs.thumb.ncols, thumbs.thumb.nrows)
    SI.handle_click!(pl(v, 4), [x0 + 0.5, y0 + 0.5])
    @test st.selection[] == SI.ConditionSelection(:ens, 2) && (cmp.a, cmp.b) == (2, 5)
    @test occursin("showing #2", st.selection_text[])
    @test SI.pick_at(thumbs, pl(v, 4), [-1.0, 0.5]) isa SI.NoSelection
    # cleared: no rings, and the comparison keeps what it showed
    SI.select!(st, SI.NoSelection())
    @test isnan(ring(map_)[1]) && (cmp.a, cmp.b) == (2, 5) && st.selection_text[] == SI.PICK_HINT
    # distribution: metric values plotted per member; reduce = :cursor follows the clock
    @test [p[2] for p in dist.points] ≈ SI.metric_values(dist.metric, pl(v, 2))
    @test !SI.uses_cursor(dist)
    SI.set_plot_option!(pl(v, 2); metric = :x, reduce = :cursor)
    @test SI.uses_cursor(dist)
    SI.go_to_frame!(st, 20)
    @test [p[2] for p in dist.points] ≈ [ens.u[i][:x][20] for i in 1:12]
    @test map_.metric.reduce === :final                         # settings belong to one plot
    # axes of the map
    SI.set_plot_option!(pl(v); x = :member, y = :metric)
    @test first.(map_.points) == 1:12
    @test_throws ArgumentError SI.set_plot_option!(pl(v); x = :nope)
    @test_throws ArgumentError SI.set_plot_option!(pl(v, 2); x = :a)
    @test_throws ArgumentError SI.set_plot_option!(pl(v); reduce = :median)
    @test map_.x === :member
    close(v)
end

@testset "a comparison opened later knows what was selected before" begin
    v = inspect(TestModels.lv_sweep_ens(); plots = [ParameterMapSpec()])
    st = v.state
    foreach(i -> SI.select!(st, SI.MemberSelection(:ens, i)), (4, 9, 9))
    SI.replace_plot!(st, 1, CompareSpec())
    c = cv(v)
    @test (c.a, c.b) == (9, 4) && !occursin("selected before", c.headline[])
    SI.select!(st, SI.MemberSelection(:ens, 4))
    @test (c.a, c.b) == (4, 9)
    close(v)
    # nothing else was selected yet: another member stands in, and the headline says so
    v = inspect(TestModels.lv_sweep_ens(); plots = [CompareSpec()])
    @test (cv(v).a, cv(v).b) == (1, 2) && endswith(cv(v).headline[], "no member selected before, showing #2")
    SI.select!(v.state, SI.MemberSelection(:ens, 2))
    @test (cv(v).a, cv(v).b) == (2, 1) && !occursin("selected before", cv(v).headline[])
    close(v)
end

@testset "parameter map: metrics stay at their values" begin
    xs, ys = [1.0, 1.0, 1.0, 2.0], [5.0, 5.0, 5.0, 7.0]
    for along in ((true, false), (false, true), (true, true), (false, false))
        x, y = copy(xs), copy(ys)
        @test SI._spread_ties!(x, y; along) == any(along)
        @test (x == xs) == !along[1] && (y == ys) == !along[2]
        @test (x[4], y[4]) == (2.0, 7.0)
    end
    v = inspect(TestModels.lv_sweep_ens(); plots = [ParameterMapSpec(; x = :metric, y = :metric)])
    m = SI.metric_values(cv(v).metric, pl(v))
    @test first.(cv(v).points) == m && last.(cv(v).points) == m
    close(v)
end

@testset "pinned members: rings, lines, comparison, export" begin
    ens = TestModels.sde_rep_ens()
    v = inspect(ens; plots = [ParameterMapSpec(), CompareSpec(), TimeseriesSpec()])
    st = v.state
    SI.pin!(st, 9)
    @test SI.item_id(SI.pin!(st, 9)) === Symbol("pin-9") && length(st.items) == 2      # pinned once
    @test_throws BoundsError SI.pin!(st, 99)
    pins(k) = cv(v, k).fig.plots[:pins][1][]
    @test only(pins(1)) == SI.Makie.Point2f(cv(v, 1).points[9]...)
    @test length(pins(3)) > 100
    SI.set_plot_option!(pl(v, 2); with = Symbol("pin-9"))
    SI.select!(st, SI.MemberSelection(:ens, 6))
    @test (cv(v, 2).a, cv(v, 2).b) == (6, 9)
    @test_throws ArgumentError SI.set_plot_option!(pl(v, 2); with = :ens)
    # one plot can leave it out, and hiding it removes it everywhere
    SI.set_item_plots!(st, Symbol("pin-9"), [3])
    @test isnan(only(pins(1))[1]) && length(pins(3)) > 100
    SI.set_item_visible!(st, Symbol("pin-9"), false)
    @test isnan(only(pins(3))[1])
    # a pinned member exports like a run of its own, with the seed it was solved with
    s = export_item(st, Symbol("pin-9"))
    @test SI.script_lowers(s) && occursin("Unverified", s) && occursin("seed = ", s)
    m = run_script(export_item(st, Symbol("pin-9"); plot = false), TestModels.sde_prob())
    @test m.sol.u[end] ≈ ens.u[9].u[end]
    SI.unpin!(st, Symbol("pin-9"))
    @test length(st.items) == 1 && cv(v, 2).with === :previous
    @test_throws ArgumentError SI.unpin!(st, :ens)
    @test_throws ArgumentError SI.pin!(inspect(TestModels.lv_sol()).state, 1)
    close(v)
end

@testset "time plot of an ensemble: members, means, hidden" begin
    v = inspect(TestModels.sde_rep_ens())      # 3 conditions × 4 replicates
    st, c = v.state, cv(v, 2)
    @test c isa SI.EnsembleSeriesCanvas && st.layout === :main_strip
    curves(key) = count(p -> isnan(p[1]), c.fig.plots[key][1][])
    @test curves(:members) == 12 && all(k -> SI.condition_mode(st, k) === :members, 1:3)
    @test occursin("#1 selected", c.fig.blocks[1].title[]) && occursin("(n=4)", c.fig.blocks[1].title[])
    SI.set_condition_mode!(st, 2, :mean)
    @test curves(:members) == 8 && curves(:means) == 1 && occursin("1 condition mean", c.fig.blocks[1].title[])
    SI.set_condition_mode!(st, 3, :hidden)
    @test curves(:members) == 4
    @test_throws ArgumentError SI.set_condition_mode!(st, 1, :nope)
    # the clock moves the line only
    n = length(c.fig.plots[:members][1][])
    SI.go_to_frame!(st, 11)
    @test only(c.fig.plots[:cursor][1][]) ≈ Float32(st.adapter.times[11]) && length(c.fig.plots[:members][1][]) == n
    SI.handle_click!(pl(v, 2), [st.adapter.times[30], 0.0])
    @test SI.current_frame(st) == 30 && st.selection[] == SI.MemberSelection(:ens, 1)
    # another series
    SI.set_series!(pl(v, 2), [only(filter(d -> d.name === :y, SI.inspectable_symbols(st.adapter)))])
    @test c.fig.blocks[1].ylabel[] == "y" && SI.plot_spec(pl(v, 2)) == TimeseriesSpec(; idxs = [:y])
    close(v)
    # above 50 members conditions start as means
    prob = TestModels.lv_prob(; tspan = (0.0, 1.0))
    sols = [solve(remake(prob; p = [a, 1.0, 3.0, 1.0]), Tsit5(); saveat = 0.1) for a in range(1.0, 2.0; length = 10) for _ in 1:6]
    w = inspect(sols)
    @test SI.condition_mode(w.state, 1) === :mean
    @test isnan(only(cv(w, 2).fig.plots[:members][1][])[1]) && count(p -> isnan(p[1]), cv(w, 2).fig.plots[:means][1][]) == 10
    close(w)
end

@testset "ensemble metrics: expressions and errors" begin
    v = inspect(TestModels.lv_sweep_ens())
    c, st, ps = cv(v), v.state, pl(v)
    old = c.metric
    @test_throws SI.SafeExprError SI.set_plot_option!(ps; metric = :expr)
    @test c.metric === old
    SI.apply_expression!(st, "x + y")
    @test occursin("array 12", st.expr_status[])
    SI.set_plot_option!(ps; metric = :expr)
    @test c.metric.value === :expr && SI.plot_spec(ps).metric === :expr
    sums = [m.sol[:x][end] + m.sol[:y][end] for m in st.adapter.members]
    @test SI.metric_values(c.metric, ps) ≈ sums
    SI.apply_expression!(st, "")
    @test c.metric.value isa SymbolDescriptor
    @test occursin("Expression cleared", ps.message[])
    close(v)
    # a spec can carry its own expression, independent of the expression box
    w = inspect(TestModels.lv_sweep_ens(); plots = [DistributionSpec(; metric = "x + y")])
    @test SI.metric_values(cv(w).metric, pl(w)) ≈ sums && SI.plot_spec(pl(w)) == DistributionSpec(; metric = "x + y")
    close(w)
    @test_throws ArgumentError inspect(TestModels.lv_sweep_ens(); plots = [DistributionSpec(; metric = :nope)])
end

@testset "the default ensemble metric is informative" begin
    # mean(u) of a periodic diffusing field is conserved: the default must skip it
    v = inspect(TestModels.heat1_ens())
    m = cv(v).metric
    @test m.value.name !== :u_mean
    @test m.value.name !== :u_min      # round-off level variation is not a signal
    @test length(unique(round.(SI.metric_values(m, pl(v)); sigdigits = 8))) > 1
    close(v)
end

@testset "field ensembles: every plot draws" begin
    for ens in (TestModels.heat2_ens(), TestModels.heat1_ens())
        v = all_plots(ens)
        st = v.state
        @test all(ps -> isempty(ps.message[]), st.plots)
        @test cv(v, 3).kind === (ndims(ens.u[1].u[1]) == 2 ? :field2d : :field1d)
        SI.go_to_frame!(st, 3)
        SI.select!(st, SI.MemberSelection(:ens, 2))
        @test all(ps -> isempty(ps.message[]), st.plots)
        close(v)
    end
end

@testset "failed members are reported and excluded" begin
    blowup(u, p, t) = p[1] * u^2
    prob = ODEProblem(blowup, 1.0, (0.0, 0.9), [0.5])
    ep = EnsembleProblem(prob; prob_func = (pr, ctx) -> remake(pr; p = [[0.5, 1.0, 2.0][ctx.sim_id]]))
    ens = with_logger(NullLogger()) do   # silence the expected dt < dtmin warning
        solve(ep, Tsit5(), EnsembleSerial(); trajectories = 3)
    end
    v = inspect(ens)
    a = v.state.adapter
    @test a.ok == [true, true, false]
    d = only(filter(d -> d.label == "members", v.state.diagnostics[]))
    @test d.level === :error && occursin("1 of 3 failed", d.message)
    close(v)
    v = all_plots(ens)
    st = v.state
    @test all(ps -> isempty(ps.message[]), st.plots)
    # failed members cannot flatten the successful ones; they are flagged, not hidden
    dist, cmp = cv(v, 2), cv(v, 3)
    SI.set_plot_option!(pl(v, 2); reduce = :max)
    SI.set_plot_option!(pl(v, 3); reduce = :max)
    okmax = maximum(SI.metric_values(dist.metric, pl(v, 2))[a.ok])
    ylim = dist.fig.blocks[1].limits[][2]
    @test ylim !== nothing && ylim[2] < 2 * okmax
    @test occursin("1 failed", dist.fig.blocks[1].title[])
    SI.select!(st, SI.MemberSelection(:ens, 3))
    @test occursin("minus #3 (failed", cmp.headline[]) && occursin("max", cmp.headline[])
    close(v)
end

@testset "non-finite metrics propagate and are reported" begin
    v = inspect(TestModels.lv_sweep_ens())
    SI.apply_expression!(v.state, "ifelse(x > 3, x / 0, x)")
    SI.set_plot_option!(pl(v); metric = :expr, reduce = :max)
    f = cv(v).fig
    @test all(isinf, SI.metric_values(cv(v).metric, pl(v)))     # max over time keeps +Inf
    @test occursin("non-finite", f.blocks[1].title[])
    @test occursin("no finite values", f.cb_label[])
    close(v)
end

@testset "distribution with one member per condition makes no mean ± std claim" begin
    title(ens) = (v = inspect(ens; plots = [DistributionSpec()]); t = cv(v).fig.blocks[1].title[]; close(v); t)
    @test occursin("no mean ± std", title(TestModels.lv_sweep_ens()))     # 12 conditions, one member each
    @test occursin("Diamonds: condition mean ± std", title(TestModels.sde_rep_ens()))     # 3 × 4 replicates
end

@testset "invariant 1: ensemble sessions are isolated" begin
    v = inspect(TestModels.sde_rep_ens())
    p2 = v.build()
    @test p2.state !== v.state && cv(p2) !== cv(v) && p2.figure !== v.figure
    @test p2.state.adapter === v.state.adapter          # shared, immutable input data
    SI.select!(p2.state, SI.MemberSelection(:ens, 9))
    SI.pin!(p2.state, 4)
    SI.replace_plot!(p2.state, 1, DistributionSpec())
    @test v.state.selection[] == SI.MemberSelection(:ens, 1) && length(v.state.items) == 1 && pl(v).kind === ParameterMapSpec
    SI.close_state!(p2.state)
    # closing a session never touches the shared ensemble
    @test SI.member_count(v.state.adapter) == 12
    SI.replace_plot!(v.state, 1, CompareSpec())
    @test isempty(pl(v).message[])
    close(v)
end

@testset "ensemble export reproduces the selected member" begin
    ens = TestModels.lv_sweep_ens()
    v = inspect(ens)
    st = v.state
    SI.select!(st, SI.MemberSelection(:ens, 6))
    s = export_item(st; plot = false)
    @test SI.script_lowers(s)
    @test occursin("selected member: #6", s) && occursin("conditions = [", s)
    patch = export_parameter_patch(st)
    @test patch == "(; a = $(TestModels.SWEEP_A[2]), b = 1.0, c = 3.0, d = $(TestModels.SWEEP_D[2]))"
    m = run_script(s, TestModels.lv_prob())
    @test m.sol[:x][end] ≈ ens.u[6][:x][end] rtol = 1.0e-6
    @test length(m.conditions) == 12
    close(v)
end

@testset "field and stochastic ensemble exports run" begin
    ens = TestModels.heat1_ens()
    v = inspect(ens)
    SI.select!(v.state, SI.MemberSelection(:ens, 3))
    s = export_item(v.state; plot = false)
    @test !occursin("sol[:u_", s)
    m = run_script(s, TestModels.heat1_prob())
    @test m.sol.t ≈ ens.u[3].t
    @test m.sol.u[end] ≈ ens.u[3].u[end] rtol = 1.0e-6
    @test SI.script_lowers(export_item(v.state; plot = true))
    close(v)

    sens = TestModels.sde_rep_ens()
    vs = inspect(sens)
    SI.select!(vs.state, SI.MemberSelection(:ens, 7))
    ss = export_item(vs.state; plot = false)
    @test occursin("seed = ", ss)
    ms = run_script(ss, TestModels.sde_prob())
    @test ms.sol.u[end] ≈ sens.u[7].u[end]
    close(vs)
end

@testset "inspect entry points for ensembles" begin
    sols = [solve(remake(TestModels.lv_prob(); p = [a, 1.0, 3.0, 1.0]), Tsit5()) for a in (1.0, 2.0)]
    v = inspect(sols)
    @test v.state.adapter isa EnsembleAdapter && SI.member_count(v.state.adapter) == 2
    close(v)
    ens = TestModels.lv_sweep_ens()
    probs = [m.prob for m in ens.u]
    v = inspect(probs, ens)
    @test v.state.adapter.probs[3] === probs[3]
    close(v)
end

@testset "members of a random prob_func" begin
    seen = Float64[]
    draw(prob, ctx) = (q = rand(); push!(seen, q); SciMLBase.remake(prob; p = [q, 1.0, 3.0, 1.0]))
    ep = SciMLBase.EnsembleProblem(TestModels.lv_prob(); prob_func = draw, output_func = TestModels.summary_output)
    ens = solve(ep, Tsit5(), SciMLBase.EnsembleSerial(); trajectories = 4)
    used = copy(seen)
    Random.seed!(7)
    v = inspect(ep, ens)
    @test rand() == (Random.seed!(7); rand())                  # the caller's random numbers are untouched
    a = v.state.adapter
    @test isempty(a.axes) && any(d -> occursin("pass `probs`", d.message), SI.sciml_diagnostics(a, 1))
    probs = [SciMLBase.remake(ep.prob; p = [q, 1.0, 3.0, 1.0]) for q in used]
    w = inspect(ep, ens; probs)
    @test only(w.state.adapter.axes).values == used
    foreach(close, (v, w))
end

@testset "members that run backwards in time" begin
    back(prob, ctx) = SciMLBase.remake(prob; tspan = (3.0, 0.0), p = [1.0 + 0.1ctx.sim_id, 1.0, 3.0, 1.0])
    ens = solve(SciMLBase.EnsembleProblem(TestModels.lv_prob(); prob_func = back), Tsit5(), SciMLBase.EnsembleSerial(); trajectories = 3)
    v = inspect(ens)
    a = v.state.adapter
    @test a.times[1] == 3.0 && a.times[end] == 0.0
    x = only(filter(d -> d.name === :x, SI.inspectable_symbols(a)))
    M = SI.member_value_matrix(a, x)
    @test all(isfinite, M) && M[:, end] ≈ [u.u[end][1] for u in ens.u]
    close(v)
end

@testset "rows of single-member conditions" begin
    v = inspect(TestModels.lv_sweep_ens())
    st, open_ = v.state, Observable(Set{Int}())
    a, item! = st.adapter, s -> SI.item_action!(st, nothing, open_, s)
    c = SI.condition_swatches(st)
    values = SI.metric_values(cv(v).metric, pl(v))
    ends = SI.Makie.to_colormap(:viridis)[[1, end]]
    @test length(c) == 12 && all(((k, e),) -> abs(c[k].r - e.r) + abs(c[k].g - e.g) + abs(c[k].b - e.b) < 1.0e-3, zip((argmin(values), argmax(values)), ends))     # as in the map
    SI.set_plot_option!(pl(v); reduce = :max)
    @test SI.condition_swatches(st) != c
    item!("hide:2")
    @test SI.condition_mode(st, 2) === :hidden
    item!("hide:2")
    @test SI.condition_mode(st, 2) === :members
    @test length(SI._item_rows(st, st.theme[], Set{Int}(), "")) == 13
    close(v)
    few = inspect(TestModels.sde_rep_ens())                  # colored in the time plot: the list uses the same colors
    @test SI.condition_swatches(few.state) == [SI.series_color(few.state.theme[], k) for k in 1:3]
    close(few)
end
