# What is drawn is what the solver found: thinned curves, runs with a part of the state, events, maps, complex states,
# color ranges.
isdefined(@__MODULE__, :again) || include(joinpath(@__DIR__, "resolve_tools.jl"))
using CommonSolve: CommonSolve
using Makie: Makie
using .MTKModels: MTKModels

crossings(ys) = count(i -> ys[i] * ys[i + 1] < 0, 1:(length(ys) - 1))
curve(a, k = 1) = SI.series_frame(a, SI.resolve_series(a, nothing)).lines[k]
state_names(a) = [d.name for d in SI.inspectable_symbols(a) if d.kind === :state]
turning(f; tspan = (0.0, 100.0)) = ODEProblem((du, u, p, t) -> (du[1] = 2pi * f * u[2]; du[2] = -2pi * f * u[1]; nothing), [1.0, 0.0], tspan)
# as `solve(turning(f); saveat = 1e-3)`, without the error of the solver
exact_turning(f) = (ts = collect(0:1.0e-3:100); SciMLBase.build_solution(turning(f), Tsit5(), ts, [[cospi(2f * t), -sinpi(2f * t)] for t in ts]; retcode = ReturnCode.Success))
grid_solution(us; ts = collect(range(0.0, 1.0, length(us)))) =
    SciMLBase.build_solution(ODEProblem((du, u, p, t) -> (du .= 0; nothing), us[1], (ts[1], ts[end])), Tsit5(), ts, us; retcode = ReturnCode.Success)

@testset "thinned series keep the extremes and the breaks" begin
    @test SI.series_indices(1.0:10.0) == 1:10
    ys = zeros(100_000)
    ys[33_333], ys[70_001] = 5.0, -7.0
    idx = SI.series_indices(ys)
    @test 33_333 in idx && 70_001 in idx && issorted(idx) && allunique(idx) && idx[1] == 1 && idx[end] == 100_000
    @test length(idx) <= SI.MAX_PLOT_POINTS + 2
    ys[50_000], ys[60_000:61_000] = NaN, fill(Inf, 1001)
    ys[60_500] = 3.0
    idx = SI.series_indices(ys)
    @test all(in(idx), (49_999, 50_000, 50_001, 59_999, 60_000, 60_500, 60_501, 61_001)) && issorted(idx)
    @test isempty(SI.series_indices(Float64[])) && length(SI.series_indices(fill(NaN, 10_000))) <= 4
    # 33 and 40 Hz: every interval of the drawn curve reaches both sides, so it fills the band of the oscillation
    for f in (33, 40)
        a = SolutionAdapter(exact_turning(f))
        for pts in (curve(a), SI.series_frame(a, SI.resolve_series(a, nothing); others = [a => SI.NO_COLOR]).others[1])
            ys = [q[2] for q in pts if !isnan(q[2])]
            @test crossings(ys) > 0.4 * length(ys)
            @test all(i -> maximum(ys[i:(i + 20)]) > 0.9 && minimum(ys[i:(i + 20)]) < -0.9, 1:20:(length(ys) - 20))
        end
    end
end

@testset "thinned paths connect only what followed each other" begin
    a = SolutionAdapter(exact_turning(40))                       # 4000 turns on one circle, 25 states each
    c = SI.phase_curve(a, SI._default_projection(a))
    @test length(c.line) < 100 && length(c.color) == length(c.line) && c.colorrange == (0.0f0, 100.0f0)
    side = 2 * sin(pi / 25)
    @test all(i -> !(hypot((c.line[i + 1] - c.line[i])...) > 1.01side), 1:(length(c.line) - 1))
    @test Set(round(Int, mod(atan(q[2], q[1]) / 2pi * 25, 25)) % 25 for q in c.line if !isnan(q[1])) == Set(0:24)      # all of it is there
    # many turns that never close: no chord across the inside
    r = 1 .+ 0.5 .* (0:50_000) ./ 50_000
    x, y = r .* cos.(0:50_000), r .* sin.(0:50_000)
    for (idx, most) in (SI.path_indices((x, y)) => SI.MAX_PATH_POINTS, SI.path_indices((x, y, r); maxn = 2000) => 2000)
        @test 100 < length(idx) <= most && idx[end] == 50_001
        steps = [(i, j) for (i, j) in zip(idx, idx[2:end]) if i != 0 && j != 0]
        @test all(((i, j),) -> j == i + 1, steps) && !isempty(steps)
    end
    @test SI.path_indices((1.0:5, 1.0:5)) == 1:5
    # breaks stay
    x[25_000] = NaN
    idx = SI.path_indices((x, y))
    @test !any(((i, j),) -> i != 0 && j != 0 && i < 25_000 < j, zip(idx, idx[2:end]))
    # resting in one place is not a break
    z = [min(t, 1.0) for t in range(0, 10, 9001)]
    @test count(==(0), SI.path_indices((z, z))) == 0
end

@testset "a run that holds a part of the state" begin
    # reads `u[3]` without a check: must never get a part of the state
    short = Ref(0)
    f(du, u, p, t) = (length(u) == 3 || (short[] += 1; return nothing); @inbounds (du[1] = u[3] - 900u[1]; du[2] = u[1] - u[2]; du[3] = -u[3]); nothing)
    prob = ODEProblem(f, [1.0, 0.0, 5.0], (0.0, 5.0))
    a = SolutionAdapter(solve(prob, Tsit5(); save_idxs = [1, 2]))
    fld = SI.arrow_field(a, SI._default_projection(a), 1, 0.0)
    @test !fld.valid && occursin("save_idxs", fld.note)
    SI.sciml_diagnostics(a, 1)
    @test short[] == 0
    v = inspect(a.sol)
    @test occursin("save_idxs", cv(v).ax.subtitle[])
    close(v)
    two = SolutionAdapter(solve(TestModels.lv_plain_prob(), Tsit5()))
    @test SI.arrow_field(two, SI._default_projection(two), 1, 0.0).valid
    turned = saved(solve(TestModels.lv_plain_prob(), Tsit5(); save_idxs = [2, 1]); solve_kwargs = (; save_idxs = [2, 1]))
    @test !SI.arrow_field(turned, SI._default_projection(turned), 1, 0.0).valid

    # plain problems: numbers of the full state
    U3 = Symbol("u[3]")
    lorenz(u0) = ODEProblem(TestModels.lorenz!, u0, (0.0, 5.0), [10.0, 28.0, 8 / 3])
    distinct, same = lorenz([1.0, 0.5, 0.0]), lorenz([1.0, 0.0, 0.0])
    full = solve(distinct, Tsit5())
    value(a, k, i) = SI.evaluate_symbol(a, SI.resolve_idx(a, k), i)
    for (idxs, names) in ([1, 3] => [U1, U3], [3, 1] => [U3, U1], [3, 1, 2] => [U3, U1, U2], 3 => [U3], [1, 2, 3] => [U1, U2, U3])
        a = SolutionAdapter(solve(distinct, Tsit5(); save_idxs = idxs))
        @test state_names(a) == names
        for k in idxs
            d = SI.resolve_idx(a, k)
            @test d.name === Symbol("u[$k]") && value(a, k, 9) == full.u[9][k] && SI.symbol_series(a, d) == [u[k] for u in full.u]
            g = SI.dense_columns(a, [d])
            @test g !== nothing && all(j -> g.cols[1][j] ≈ full(g.t[j])[k], eachindex(g.t))
        end
        @test [d.name for d in SI.resolve_symbols(a) if d.kind === :state] == [U1, U2, U3]
        length(idxs) == 3 || @test_throws "was not saved" SI.resolve_idx(a, 2)
    end
    @test_throws "`u[2]` was not saved" SI.resolve_idx(SolutionAdapter(solve(distinct, Tsit5(); save_idxs = [1, 3])), U2)
    # the start values do not tell, but the caller or the problem does
    sol = solve(same, Tsit5(); save_idxs = [1, 3])
    unknown = SolutionAdapter(sol)
    @test state_names(unknown) == [Symbol("saved[1]"), Symbol("saved[2]")] && occursin("not known", SI.resolve_idx(unknown, Symbol("saved[2]")).description)
    @test state_names(saved(sol; solve_kwargs = (; save_idxs = [1, 3]))) == [U1, U3]
    @test state_names(SolutionAdapter(solve(ODEProblem(TestModels.lorenz!, same.u0, same.tspan, same.p; save_idxs = [1, 3]), Tsit5()))) == [U1, U3]
    # solved again: the same part, also when the new start values do not tell which
    a = checked(solve(distinct, Tsit5(); save_idxs = [1, 3]))
    o = again(a, U2 => 0.0)
    @test o.status === :done && state_names(o.adapter) == [U1, U3] && o.adapter.sol.u[1] == [1.0, 0.0]
    # a script that saves everything reads the right state
    v = inspect(solve(distinct, Tsit5(); save_idxs = [1, 3]); plots = [TimeseriesSpec(; idxs = [3])])
    @test occursin("getindex.(sol.u, 3)", export_item(v.state))
    close(v)

    # named states: what was not saved is not there
    prob = remake(TestModels.lorenz_prob(); tspan = (0.0, 5.0))
    full = solve(prob, Tsit5())
    for idxs in ([1, 3], [:z, :x], 3, :z)
        a = SolutionAdapter(solve(prob, Tsit5(); save_idxs = idxs))
        @test state_names(a) == (idxs in (3, :z) ? [:z] : [:x, :z])
        d = SI.resolve_idx(a, :z)
        @test SI.symbol_series(a, d) == full[:z] && SI.evaluate_symbol(a, d, 7) == full[:z][7]
        @test all(((t, z),) -> z ≈ full(t; idxs = 3), zip(SI.dense_columns(a, [d]).t, SI.dense_columns(a, [d]).cols[1]))
        @test_throws "`y` was not saved" SI.resolve_idx(a, :y)
        @test [d.name for d in SI.resolve_symbols(a) if d.kind === :state] == [:x, :y, :z]
        v = inspect(a.sol)
        @test SI.script_lowers(export_item(v.state))
        close(v)
    end
end

@testset "a part of the state: observed quantities only where they are known" begin
    prob = ODEProblem(MTKModels.mtk_nested(), [], (0.0, 5.0))        # s = a.u + b.u
    names(sol, kind) = Set(d.name for d in SI.inspectable_symbols(SolutionAdapter(sol)) if d.kind === kind)
    full = solve(prob, Tsit5())
    both = solve(prob, Tsit5(); save_idxs = [:a₊u, :b₊u])
    @test names(full, :state) == Set([:w, :a₊u, :b₊u]) && :s in names(full, :observed)
    @test names(both, :state) == Set([:a₊u, :b₊u]) && :s in names(both, :observed)
    a = SolutionAdapter(both)
    @test SI.symbol_series(a, SI.resolve_idx(a, :s)) ≈ full[:s]
    one = solve(prob, Tsit5(); save_idxs = [:w, :a₊u])
    @test names(one, :state) == Set([:w, :a₊u]) && !(:s in names(one, :observed))
end

@testset "events: the drawn curve has the state after them" begin
    dose = DiscreteCallback((u, t, i) -> t == 12, i -> (i.u[1] += 10))
    prob = ODEProblem(decay!, [10.0], (0.0, 24.0), [0.5])
    sol = solve(prob, Tsit5(); callback = dose, tstops = [12.0])
    a = SolutionAdapter(sol)
    peak = maximum(u[1] for (u, t) in zip(sol.u, sol.t) if t >= 12)
    @test maximum(q[2] for q in curve(a) if q[1] >= 12) == Float32(peak)
    g = SI.dense_columns(a, [SI.resolve_idx(a, 1)])
    @test count(==(12.0), g.t) == 2 && issorted(g.t)
    path = SI.phase_curve(a, [SI.resolve_idx(a, 0), SI.resolve_idx(a, 1)])
    @test maximum(q[2] for q in path.line if q[1] >= 12) == Float32(peak)
end

@testset "maps and jumps hold their value" begin
    sol = solve(DiscreteProblem((u, p, t) -> u .+ 1.0, [0.0], (0, 5)))
    a = SolutionAdapter(sol)
    @test curve(a)[1:5] == Makie.Point2f[(0, 0), (1, 0), (1, 1), (2, 1), (2, 2)] && curve(a)[end] == Makie.Point2f(5, 5)
    e = SI.resolve_idx(a, "2 * u[1]")
    @test SI.series_frame(a, [e]).lines[1][1:3] == Makie.Point2f[(0, 0), (1, 0), (1, 2)]
    jumps = JumpProblem(DiscreteProblem([10], (0.0, 5.0), [1.0]), Direct(), ConstantRateJump((u, p, t) -> p[1] * u[1], i -> (i.u[1] -= 1; nothing)); save_positions = (false, true))
    s = solve(jumps, SSAStepper(); seed = 3)
    pts = curve(SolutionAdapter(s; prob = jumps))
    @test all(i -> pts[i][1] == pts[i + 1][1] || pts[i][2] == pts[i + 1][2], 1:(length(pts) - 1))
end

@testset "live expressions are drawn from every step" begin
    v = inspect(turning(1; tspan = (0.0, 1.0e4)), Tsit5(); plots = [TimeseriesSpec()])
    st, a = v.state, v.state.adapter
    CommonSolve.step!(v.controller, 6000)
    SI.apply_expression!(st, "u[1] * u[2]")
    c = SI.expr_curve(st)
    @test length(c.t) == 6001 && c.y == [u[1] * u[2] for u in a.us]
    CommonSolve.step!(v.controller, 10)
    @test SI.expr_curve(st).y == [u[1] * u[2] for u in a.us]
    # only so many are kept
    for k in 1:30
        SI.apply_expression!(st, "$k * u[1]")
    end
    @test count(d -> d.kind === :expr, keys(a.step_cache)) <= SI.MAX_KEPT_EXPRESSIONS && SI.expr_curve(st).y ≈ [30u[1] for u in a.us]
    close(v)
end

@testset "the color range knows every frame" begin
    us = [fill(sin(k / 9), 6, 5) for k in 1:20_001]
    us[7778][2, 3] = 40.0
    us[7779][2, 3] = -30.0
    sol = grid_solution(us)
    @test fieldslice(sol).plot.field[].colorrange == (-30.0f0, 40.0f0)
    v = inspect(sol)
    @test cv(v).box[].data.colorrange == (-30.0f0, 40.0f0)
    close(v)
    # when there is no time for all: an even sample, and the frame that is shown
    r, whole = SI.field_range(i -> us[i], length(us); shown = 7778, maxn = 200)
    @test !whole && r[2] == 40 && isapprox(r[1], -1; atol = 0.01)
    visited = Int[]
    @test SI.field_range(i -> (push!(visited, i); us[i]), 1000) == ((Float32(minimum(minimum, us[1:1000])), Float32(maximum(maximum, us[1:1000]))), true)
    @test sort(visited[2:end]) == 1:1000
    @test !last(SI.field_range(i -> (sleep(0.01); us[i]), 1000; seconds = 0.05))
    v = inspect(sol; plots = [FieldSliceSpec(; range = :global)])
    c, ps = cv(v), pl(v)
    c.global_range = (first(c.global_range), (-1.0f0, 1.0f0), false)          # as after a sample
    SI.go_to_frame!(v.state, 7778)
    @test c.box[].data.colorrange == (-1.0f0, 40.0f0)
    close(v)
end

@testset "complex states are drawn by their real part, which the label says" begin
    prob = ODEProblem((u, p, t) -> [(im * p[1] - 0.1) * u[1], u[1]], [1.0 + 2.0im, 0.0im], (0.0, 5.0), [1.0])
    sol = solve(prob, Tsit5())
    v = inspect(sol; plots = [PhaseSpec(; encoding = :speed), TimeseriesSpec()])
    f = cv(v, 2).box[].data
    @test f.labels == ["Re u[1]", "Re u[2]"] && f.lines[1][1] == Makie.Point2f(0, 1) && !any(q -> any(isnan, q), f.lines[1])
    @test !any(q -> any(isnan, q), cv(v).box[].data.line)
    SI.apply_expression!(v.state, "u[1] + 1")
    @test occursin("use real, imag, abs or angle", v.state.expr_status[]) && SI._is_empty(cv(v, 2).box[].data.expr_line)
    SI.apply_expression!(v.state, "imag(u[1])")
    @test cv(v, 2).box[].data.expr_line == [Makie.Point2f(t, imag(u[1])) for (t, u) in zip(sol.t, sol.u)] && v.state.expr_status[] == "imag(u[1]) = 2.0"
    close(v)
    v = inspect(prob, Tsit5())
    CommonSolve.step!(v.controller, 3)
    @test cv(v, 2).box[].data.labels[1] == "Re u[1]" && !any(q -> any(isnan, q), cv(v, 2).box[].data.lines[1])
    close(v)
    v = inspect(grid_solution([[k * (i + j * im) for i in 1:4, j in 1:3] for k in 1:5]); plots = [FieldSliceSpec(), TimeseriesSpec()])
    @test cv(v).box[].data.values == Float32[i for i in 1:4, j in 1:3] && startswith(cv(v).cb_label[], "Re u")
    for enc in (:gradient, :sign, :delta_t0)
        SI.set_encoding!(pl(v), enc)
        @test all(isfinite, cv(v).box[].data.values)
    end
    close(v)
end

@testset "what an expression does not know about parameters" begin
    change = DiscreteCallback((u, t, i) -> t == 5, i -> (i.p[1] = 0.1))
    v = inspect(solve(decay_prob(), Tsit5(); callback = change, tstops = [5.0]))
    SI.apply_expression!(v.state, "p[1] * u[1]")
    @test occursin("p[1] as at the end of the run", v.state.expr_status[])
    SI.apply_expression!(v.state, "2 * u[1]")
    @test !occursin("end of the run", v.state.expr_status[])
    close(v)
    v = inspect(solve(decay_prob(), Tsit5()))
    SI.apply_expression!(v.state, "p[1] * u[1]")
    @test v.state.expr_status[] == "p[1] * u[1] = 1.0"
    close(v)
end

@testset "zooming into a thinned time curve draws more of its points" begin
    a = exact_turning(30)                                        # 100,001 frames, 33 for each period
    v = inspect(a; plots = [TimeseriesSpec(; idxs = [1])])
    c = cv(v)
    line() = c.box[].data.lines[1]
    # largest distance of the drawn curve from the one that was saved, over three periods
    function worst()
        pts, w = line(), 0.0
        for t in range(50.0, 50.1, 500)
            k = searchsortedlast(first.(pts), t)
            (t0, y0), (t1, y1) = pts[k], pts[k + 1]
            w = max(w, abs(y0 + (t - t0) / (t1 - t0) * (y1 - y0) - cospi(60t)))
        end
        return w
    end
    whole = length(line())
    @test worst() > 1 && c.window === nothing
    Makie.limits!(c.ax, 50.0, 50.1, -1.1, 1.1)
    @test worst() < 0.03 && length(line()) < 1.3 * SI.MAX_PLOT_POINTS
    @test issorted(first.(line())) && line()[1][1] == 0 && line()[end][1] == 100
    # moving a little changes nothing, going back restores the whole
    n = c.box[].version
    Makie.limits!(c.ax, 50.02, 50.12, -1.1, 1.1)
    @test c.box[].version == n && c.ax.finallimits[].origin[1] ≈ 50.02
    Makie.autolimits!(c.ax)
    @test c.window === nothing && length(line()) == whole
    close(v)
    # a run that goes backwards in time
    ts, ys = collect(100.0:-0.001:0), sin.(0:100_000)
    idx = SI.series_indices(ts, ys, (50.0, 51.0))
    @test issubset(findall(t -> 50 <= t <= 51, ts), idx) && issorted(idx) && allunique(idx)
    # neither a run that is not thinned nor a live one follows the limits
    for v in (inspect(TestModels.lv_sol()), inspect(TestModels.lv_prob(), Tsit5()))
        k = findfirst(p -> p.canvas isa SI.TimeseriesCanvas, v.state.plots)
        Makie.limits!(cv(v, k).ax, 1.0, 1.1, 0.0, 1.0)
        @test cv(v, k).window === nothing
        close(v)
    end
end

@testset "live runs know their start after they dropped it" begin
    finish!(v) = while !SI.integrator_finished(SI.active_integ(v.controller)); CommonSolve.step!(v.controller, 1); end
    v = inspect(TestModels.heat2_prob(), Tsit5(); max_history = 4)
    finish!(v)
    a, u0 = v.state.adapter, TestModels.heat2_prob().u0
    @test a.trimmed !== nothing && a.us[1] != u0 && SI.start_frame(a).t == 0
    @test SI.field_values(a, :delta_t0, SI.frame_count(a)) == a.us[end] .- u0
    # a run that starts again has another start
    SI.restart!(v.controller)
    @test a.start === nothing && all(iszero, SI.field_values(a, :delta_t0, 1))
    close(v)
    v = inspect(TestModels.oscillator_prob(), Tsit5(); max_history = 10, invariants = ["v^2 + 4*q^2"])
    finish!(v)
    a = v.state.adapter
    energy(u) = u[2]^2 + 4u[1]^2
    drift = abs(energy(a.us[end]) - energy(a.prob.u0)) / energy(a.prob.u0)
    @test any(d -> d.label == "drift" && occursin("rel. drift $(SI._fmt(drift; d = 3)) here", d.message) && occursin("vs the start", d.message), SI.sciml_diagnostics(a, SI.frame_count(a)))
    close(v)
end

@testset "the gradient of a slice is taken within it" begin
    # 100 between the two species, 1 from row to row
    u = [Float64(i) + 100s for i in 1:6, j in 1:5, s in 1:2]
    v = inspect(grid_solution([u, u]); plots = [FieldSliceSpec(; axis = 3, index = 1, encoding = :gradient)])
    c = cv(v)
    @test c.box[].data.values == ones(6, 5) && c.cb_label[] == "Gradient |∇u| along axis 1 and axis 2"
    SI.select!(pl(v), SI.SiteSelection(:A, (3, 3, 1)))
    @test occursin("along axis 1 and axis 2 = 1.0", SI.selection_note(c, pl(v), pl(v).selection[]))
    SI.set_slice!(c, pl(v), 1, 2)
    @test c.box[].data.values == fill(100, 5, 2) && c.cb_label[] == "Gradient |∇u| along axis 2 and axis 3"
    close(v)
end

@testset "a kymograph says that it leaves out frames" begin
    title(n) = (v = inspect(grid_solution([fill(cospi(k), 128) .+ (1:128) for k in 1:n]); plots = [KymographSpec()]); s = cv(v).ax.title[]; close(v); s)
    @test title(600) == "Field kymograph"
    @test title(6001) == "Field kymograph · 600 of 6001 frames, evenly spaced"
end

@testset "a coarser grid for a path makes no false connections" begin
    t = range(0, 2000, 200_001)
    r = 3 .+ cos.(sqrt(2) .* t)
    for cols in ((r .* cos.(t), r .* sin.(t)), (r .* cos.(t), r .* sin.(t), sin.(sqrt(2) .* t)))
        idx = SI.path_indices(cols)
        @test length(idx) <= SI.MAX_PATH_POINTS
        path = SI._unit_path(cols, Tuple(Float64.(extrema(c)) for c in cols))
        cell = sqrt(length(cols)) / (SI.PATH_CELLS[length(cols)] ÷ 2)
        # what is left out between two joined rows stayed close to the line that is drawn
        @test all(((i, j),) -> i == 0 || j == 0 || all(q -> SI._off_line(path[q], path[i], path[j]) <= 1.2cell, i:j), zip(idx, idx[2:end]))
    end

    # a curve that stays apart from itself is drawn without gaps
    t = range(0, 1, 60_000)
    idx = SI.path_indices((t .* cospi.(240 .* t), t .* sinpi.(240 .* t)))
    @test length(idx) <= SI.MAX_PATH_POINTS
    @test count(==(0), idx) < 20
end
