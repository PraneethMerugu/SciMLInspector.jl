# The plots as Makie recipes, without a session: what they draw, their limits, legends and color bars.
using Test
using SciMLInspector
using SciMLBase: ContinuousCallback, solve
using OrdinaryDiffEqTsit5: Tsit5
using OrdinaryDiffEqRosenbrock: Rodas5P
using Makie: Makie, Axis, Axis3, Colorbar, Figure, Legend, Observable
const SI = SciMLInspector
using .TestModels

drawn(p, T) = [q for q in p.plots if q isa T && q.visible[]]
points(p) = filter(q -> !any(isnan, q), Makie.to_value(p[1]))
longest(p, T) = argmax(q -> length(points(q)), drawn(p, T))
box(p) = (r = Makie.data_limits(p); (r.origin, r.origin .+ r.widths))
inside(q, (lo, hi)) = all(lo .- 1.0f-3 .<= Makie.to_ndim(Makie.Vec3d, Makie.Point(q), 0) .<= hi .+ 1.0f-3)

@testset "phaseportrait" begin
    sol = TestModels.lv_sol()
    fap = phaseportrait(sol)
    @test fap.axis isa Axis
    p = fap.plot
    @test length(drawn(p, Makie.Lines)) >= 1 && !isempty(drawn(p, Makie.Arrows2D))
    @test all(q -> inside(q, box(p)), points(longest(p, Makie.Lines)))
    @test Colorbar(fap.figure[1, 2], p).limits[][2] ≈ 10
    @test phaseportrait(TestModels.lorenz_sol()).axis isa Axis3
    p = phaseportrait(sol; idxs = (:x, "x + y"), encoding = :speed, vector_field = false, at = 2.0).plot
    @test isempty(drawn(p, Makie.Arrows2D)) && length(points(longest(p, Makie.Scatter))) == 1
    @test_throws Exception phaseportrait(sol; idxs = (:x, :nothing_like_it))
    # into an existing axis, and a solution that changes
    f = Figure()
    s = Observable(sol)
    p = phaseportrait!(Axis(f[1, 1]), s; color = :red)
    before = length(points(longest(p, Makie.Lines)))
    s[] = solve(TestModels.lv_prob(), Tsit5(); saveat = 1.0, dense = false)
    @test length(points(longest(p, Makie.Lines))) != before
end

@testset "timeseriesplot" begin
    sol = TestModels.lv_sol()
    fap = timeseriesplot(sol)
    p = fap.plot
    @test length(drawn(p, Makie.Lines)) == 2 && [q.label[] for q in Makie.get_plots(p)] == ["x", "y"]
    @test Legend(fap.figure[1, 2], fap.axis) isa Legend
    n = timeseriesplot(sol; idxs = [:x, "x + y"], transform = :normalized, at = 3.0).plot
    lo, hi = box(n)
    @test lo[2] ≈ 0 && hi[2] ≈ 1 && length(drawn(n, Makie.VLines)) == 1
    @test_throws Exception timeseriesplot(sol; transform = :sqrt)
end

@testset "fieldslice" begin
    heat = (p) -> only(q for q in p.plots if q isa Makie.Heatmap)
    sol = TestModels.heat2_sol()
    fap = fieldslice(sol)
    p = fap.plot
    @test Makie.to_value(heat(p)[3]) ≈ Float32.(sol.u[end]) && all(Tuple(heat(p).colorrange[]) .≈ (minimum(minimum, sol.u), maximum(maximum, sol.u)))
    @test all(Colorbar(fap.figure[1, 2], p).limits[] .≈ Tuple(heat(p).colorrange[]))
    p = fieldslice(sol; at = 0.0, range = :frame).plot
    @test Makie.to_value(heat(p)[3]) ≈ Float32.(sol.u[1]) && all(Tuple(heat(p).colorrange[]) .≈ extrema(sol.u[1]))
    p = fieldslice(sol; encoding = :delta_t0).plot
    lo, hi = heat(p).colorrange[]
    @test lo == -hi && p.field[].diverging                       # zero in the middle
    k = fieldslice(TestModels.heat1_sol(); at = 1.0).plot        # against time
    @test size(Makie.to_value(heat(k)[3]), 1) == length(TestModels.heat1_sol().t) && length(drawn(k, Makie.VLines)) == 1
    @test_throws Exception fieldslice(sol; encoding = :nothing_like_it)
    @test_throws Exception fieldslice(sol; at = 1.0e6)
end

@testset "stepsizeplot" begin
    sol = TestModels.lv_sol()
    p = stepsizeplot(sol; axis = (; yscale = log10)).plot
    own = points(only(drawn(p, Makie.Lines)))
    @test Float64[q[2] for q in own] ≈ diff(unique(sol.t)) rtol = 1.0e-5
    @test isempty(drawn(p, Makie.VLines))
    # with `saveat` the steps are not known: an empty plot
    p = stepsizeplot(solve(TestModels.lv_prob(), Tsit5(); saveat = 0.5)).plot
    @test isempty(drawn(p, Makie.Lines)) && occursin("saveat", p.steps[].note)
    # events
    cb = ContinuousCallback((u, t, i) -> u[1] - 3.0, i -> (i.u[1] = 2.0; nothing))
    p = stepsizeplot(solve(TestModels.lv_prob(), Tsit5(); callback = cb); at = 1.0).plot
    @test length(drawn(p, Makie.VLines)) == 2
    # plain numbers at the ticks, few or many decades
    ticks(lo, hi) = SI.Makie.get_ticks(SI.LogNumbers(), log10, SI.Makie.automatic, lo, hi)
    @test length(first(ticks(0.07, 0.34))) >= 3 && all(!occursin("^", x) for x in last(ticks(0.07, 0.34)))
    @test first(ticks(1.0e-3, 2.0)) ≈ [0.001, 0.01, 0.1, 1.0]
    @test 3 <= length(first(ticks(1.0e-12, 10.0))) <= 8
    @test all(0.110 .<= first(ticks(0.110, 0.112)) .<= 0.112) && length(first(ticks(0.110, 0.112))) >= 2
    # a long run keeps its smallest and largest steps
    s = SI.StepSizes(collect(1.0:10_000.0), [i == 4321 ? 1.0e-9 : i == 777 ? 50.0 : 1.0 for i in 1:10_000], nothing, nothing, Float64[], SI.available())
    t, dt = SI._step_curve(s)
    @test length(t) <= SI.STEP_CURVE_POINTS && issorted(t) && minimum(dt) == 1.0e-9 && maximum(dt) == 50.0
end

@testset "the step size plot in a view" begin
    v = inspect(TestModels.lv_sol(); plots = [StepSizeSpec(), TimeseriesSpec()])
    st = v.state
    ps = st.plots[1]
    @test SI.plot_spec(ps) == StepSizeSpec() && st.plots[1].canvas.ax.yscale[] === log10
    @test isempty(ps.canvas.box[].data.note)
    tr = SI.set_trial_value!(st, :A, only(filter(d -> d.name === :a, SI.resolve_symbols(st.adapter))), 2.0)
    wait(tr.resolver)
    f = ps.canvas.box[].data
    @test !SI._is_empty(f.others) && f.color == SI.NO_COLOR                   # the faint original
    @test occursin("StepSizeSpec()", SI.workspace_code(st))
    @test occursin("step size", SI.export_item(st)) && SI.script_lowers(SI.export_item(st))
    st.theme[] = SI.InspectorTheme(:light)
    @test ps.canvas.plot.linecolor[] == SI.series_color(st.theme[], 1)
    close(v)
    kinds = SI.plot_kinds(st.adapter)
    @test StepSizeSpec in kinds
    sparse = SI.SolutionAdapter(solve(TestModels.lv_prob(), Tsit5(); saveat = 0.5))
    @test startswith(SI.plot_availability(StepSizeSpec, sparse).reason, "is not known")
    # live: rejected attempts are marked, and the plot grows with the run
    v = inspect(TestModels.lv_prob(), Rodas5P(); plots = [StepSizeSpec()])
    @test v.state.plots[1].canvas.ax.subtitle[] == "no steps yet"
    SI.CommonSolve.step!(v.controller, 3)
    @test length(points(v.state.plots[1].canvas.plot.plots[3])) == 3 && isempty(v.state.plots[1].canvas.ax.subtitle[])
    close(v)
end
