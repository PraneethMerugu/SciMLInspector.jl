# Plot specs, links between plots, layouts, and adding, replacing and removing plots.

using Test
using SciMLInspector
using CommonSolve: CommonSolve
using SciMLBase: remake, solve
using OrdinaryDiffEqTsit5: Tsit5
using Observables: Observable
const SI = SciMLInspector
using .TestModels

kinds(v) = [ps.kind for ps in v.state.plots]
wait_ui(st) = (lock(() -> nothing, st.ui_lock); yield())
# run a header action and wait for the task it starts
function act!(st, action)
    problem = Observable("")
    SI.plot_action!(st, action, problem)
    for _ in 1:3
        wait_ui(st)
    end
    return problem[]
end

@testset "specs are data: code, equality, checks" begin
    for s in (
            PhaseSpec(; idxs = (:x, :z), encoding = :speed), PhaseSpec(; vector_field = false), PhaseSpec(; idxs = (Symbol("u[1]"), :y)), PhaseSpec(; idxs = (0, "x + y", 2)),
            TimeseriesSpec(; idxs = [:x], encoding = :log10), TimeseriesSpec(; idxs = [:x, 2, "x + y"]), FieldSliceSpec(; range = :global, axis = 1, index = 4), KymographSpec(; encoding = :sign),
            SummarySpec(), ParameterMapSpec(; x = :a, metric = "x + y", reduce = :max), DistributionSpec(; metric = :x), ThumbnailSpec(),
            CompareSpec(; with = Symbol("pin-9")),
        )
        @test eval(Meta.parse(repr(s))) == s && hash(eval(Meta.parse(repr(s)))) == hash(s)
    end
    @test repr(PhaseSpec()) == "PhaseSpec()" && repr(TimeseriesSpec(; idxs = [:x])) == "TimeseriesSpec(; idxs = [:x])"
    @test PhaseSpec() != PhaseSpec(; encoding = :speed)
    for bad in (
            () -> PhaseSpec(; idxs = (:x,)), () -> PhaseSpec(; idxs = [:x, :y]), () -> PhaseSpec(; idxs = :x), () -> PhaseSpec(; idxs = (:x, -1)),
            () -> TimeseriesSpec(; idxs = (:x, :y)), () -> TimeseriesSpec(; idxs = [sin]), () -> FieldSliceSpec(; range = :nope), () -> FieldSliceSpec(; axis = 4),
            () -> DistributionSpec(; reduce = :nope), () -> SI.WorkspaceSpec([]), () -> SI.WorkspaceSpec(fill(PhaseSpec(), 5)),
            () -> SI.WorkspaceSpec([PhaseSpec()]; layout = :grid), () -> SI.WorkspaceSpec([PhaseSpec(), PhaseSpec()]; layout = :single),
            () -> SI.WorkspaceSpec([PhaseSpec, TimeseriesSpec]), () -> SI.WorkspaceSpec([PhaseSpec()]; links = []),
        )
        @test_throws ArgumentError bad()
    end
    @test SI.WorkspaceSpec([PhaseSpec()]).layout === :single
    @test SI.WorkspaceSpec([PhaseSpec(), TimeseriesSpec()]).layout === :main_strip
    @test SI.WorkspaceSpec([PhaseSpec(), PhaseSpec()]).layout === :grid
end

@testset "current settings read back as a spec that rebuilds the view" begin
    v = inspect(TestModels.lorenz_sol(); plots = [PhaseSpec(; idxs = (:x, :z), encoding = :speed), TimeseriesSpec(; idxs = [:z])], layout = :stack)
    w = SI.workspace_spec(v.state)
    @test w.plots == [PhaseSpec(; idxs = (:x, :z), encoding = :speed), TimeseriesSpec(; idxs = [:z])] && w.layout === :stack
    SI.set_encoding!(pl(v, 2), :log10)
    SI.set_projection!(cv(v), pl(v), cv(v).projection_options[1])
    SI.set_link!(pl(v, 2), SI.ShareCursor(), false)
    w = SI.workspace_spec(v.state)
    @test w.plots == [PhaseSpec(; idxs = (:x, :y, :z), encoding = :speed), TimeseriesSpec(; idxs = [:z], encoding = :log10)]
    @test w.own == [2 => (; cursor = 0.0)]
    st = SI.mount_workspace!(SI.SessionState(SolutionAdapter(TestModels.lorenz_sol())), w)
    @test SI.workspace_spec(st) == w
    close(v); SI.close_state!(st)
    f = inspect(TestModels.heat3_sol(); plots = [FieldSliceSpec(; axis = 1, index = 2, range = :global, encoding = :gradient)])
    @test SI.plot_spec(pl(f)) == FieldSliceSpec(; axis = 1, index = 2, range = :global, encoding = :gradient)
    close(f)
    @test_throws ArgumentError inspect(TestModels.lv_sol(); plots = [PhaseSpec(; encoding = :nope)])
end

@testset "what cannot be shown says why" begin
    reason(S, a) = SI.plot_availability(S, a).reason
    lv, h1, h2 = SolutionAdapter(TestModels.lv_sol()), SolutionAdapter(TestModels.heat1_sol()), SolutionAdapter(TestModels.heat2_sol())
    @test isempty(reason(PhaseSpec, lv)) && occursin("2-D or 3-D field", reason(FieldSliceSpec, lv))
    @test occursin("two scalar states", reason(PhaseSpec, h2)) && isempty(reason(FieldSliceSpec, h2)) && occursin("1-D", reason(KymographSpec, h2))
    @test isempty(reason(KymographSpec, h1))
    ens = inspect(TestModels.lv_sweep_ens()).state.adapter
    @test occursin("not an ensemble", reason(PhaseSpec, ens)) && !isempty(reason(DistributionSpec, lv))
    err = try inspect(TestModels.lv_sol(); plots = [FieldSliceSpec()]) catch e; e end
    @test err isa ArgumentError && err.msg == "Field needs a 2-D or 3-D field"
end

@testset "linked plots share clock and selection; unlinked ones keep their own" begin
    v = inspect(TestModels.heat2_sol(); plots = [FieldSliceSpec(), FieldSliceSpec(; encoding = :gradient), TimeseriesSpec()])
    st, a, b, ts = v.state, pl(v, 1), pl(v, 2), pl(v, 3)
    @test st.layout === :main_strip
    SI.go_to_frame!(st, 4)
    @test all(ps -> SI.current_frame(ps) == 4, st.plots)
    SI.handle_click!(a, [3.0, 4.0])
    @test all(ps -> ps.selection[] == SI.SiteSelection(:A, (3, 4)), st.plots)
    @test only(SI._site_mark(b.canvas, b)) == SI.Makie.Point2f(3, 4)
    # plots with different encodings of one run do not touch each other's channels
    @test a.encoding[].id === :value && b.encoding[].id === :gradient && !haskey(a.channels, :gradient) && haskey(b.channels, :gradient)
    @test occursin("Gradient", st.selection_text[])                                     # what plot 2 adds to the readout

    # plot 2 stays at its own time and place
    SI.set_link!(b, SI.ShareCursor(), false)
    SI.set_link!(b, SI.ShareSelection(), false)
    z = copy(b.canvas.box[].data.values)
    SI.go_to_frame!(st, 9)
    @test SI.current_frame(a) == 9 && SI.current_frame(b) == 4 && b.canvas.box[].data.values == z
    SI.handle_click!(b, [7.0, 8.0])
    @test st.selection[] == SI.SiteSelection(:A, (3, 4)) && b.selection[] == SI.SiteSelection(:A, (7, 8))
    @test occursin("stays at t = ", SI.own_values(b)) && occursin("own selection: A · site (7, 8)", SI.own_values(b))
    @test isempty(SI.own_values(a))
    # linking it again shows the shared time and selection
    SI.set_link!(b, SI.ShareCursor(), true)
    SI.set_link!(b, SI.ShareSelection(), true)
    @test SI.current_frame(b) == 9 && b.selection[] == st.selection[] && isempty(SI.own_values(b))

    # the series of the selection is a link of its own
    @test length(ts.canvas.box[].data.selected) == length(st.adapter.sol.t)
    SI.set_link!(ts, SI.SelectionAsSeries(), false)
    @test length(ts.canvas.box[].data.selected) == 1
    @test_throws ArgumentError SI.set_link!(a, SI.SelectionAsSeries(), true)
    # an unlinked time plot moves only its own clock
    SI.set_link!(ts, SI.ShareCursor(), false)
    SI.handle_click!(ts, [st.adapter.sol.t[2], 0.0])
    @test SI.current_frame(ts) == 2 && SI.current_frame(st) == 9
    close(v)

    # plots without a time axis have no clock to share
    e = inspect(TestModels.lv_sweep_ens())
    @test occursin("does not depend on time", SI.link_availability(SI.ShareCursor(), cv(e)).reason)
    SI.set_plot_option!(pl(e); reduce = :cursor)
    @test SI.link_availability(SI.ShareCursor(), cv(e)).ok
    close(e)
end

@testset "an unlinked plot stands still while a live run advances" begin
    v = inspect(TestModels.lv_prob(), Tsit5(); plots = [PhaseSpec(), PhaseSpec()])
    ctrl, st = v.controller, v.state
    CommonSolve.step!(ctrl, 5)
    SI.set_link!(pl(v, 2), SI.ShareCursor(), false)
    CommonSolve.step!(ctrl, 5)
    mark(k) = last(SI.compute_phase_marks(cv(v, k), pl(v, k)).at)
    @test mark(1) == SI.Makie.Point2f(st.adapter.us[11]...) && mark(2) == SI.Makie.Point2f(st.adapter.us[6]...)
    @test SI.is_following(st) && !SI.is_following(pl(v, 2))
    # each plot has its own click tool
    pl(v, 2).tool[] = SI.PerturbStateTool()
    SI.handle_click!(pl(v, 1), Float64.(st.adapter.us[3]))
    @test st.selection[] isa SI.StatePoint && SI.active_integ(ctrl).u == st.adapter.us[end]
    SI.handle_click!(pl(v, 2), [1.1, 1.2])
    @test SI.active_integ(ctrl).u == [1.1, 1.2]
    # an item can be left out of one plot
    SI.fork!(ctrl)
    SI.set_item_plots!(st, :A, [2])
    @test length(cv(v, 1).box[].data.others) == 1 && length(cv(v, 2).box[].data.others) > 1
    SI.add_plot!(st, PhaseSpec())                                # goes to slot 3, or 2 next to a strip
    @test length(cv(v, 3).box[].data.others) == 1
    SI.remove_plot!(st, 3)
    SI.set_layout!(st, :main_strip)
    SI.add_plot!(st, PhaseSpec())
    @test st.appearances[:A].plots == [3] && length(cv(v, 2).box[].data.others) == 1
    SI.remove_plot!(st, 2)
    SI.remove_plot!(st, 1)                                       # the restriction follows the plot to its new slot
    @test st.appearances[:A].plots == [1] && length(cv(v, 1).box[].data.others) > 1
    close(v)
end

@testset "plots change while a run plays" begin
    v = inspect(TestModels.lv_prob(; tspan = (0.0, 1.0e4)), Tsit5())
    ctrl, st = v.controller, v.state
    SI.play!(ctrl)
    for _ in 1:4
        SI.add_plot!(st, PhaseSpec(; encoding = :speed)); sleep(0.05)
        SI.replace_plot!(st, 2, TimeseriesSpec()); sleep(0.05)
        SI.remove_plot!(st, 2); sleep(0.05)
    end
    @test ctrl.status[] === :running
    n = SI.frame_count(st.adapter)
    @test timedwait(() -> SI.frame_count(st.adapter) > n, 10) === :ok
    SI.pause!(ctrl)
    @test kinds(v) == [PhaseSpec, TimeseriesSpec] && all(ps -> isempty(ps.message[]), st.plots)
    @test SI.current_frame(st) == SI.frame_count(st.adapter)
    close(v)
end

@testset "adding, replacing and removing plots" begin
    v = inspect(TestModels.lv_sol())
    st = v.state
    ps = SI.add_plot!(st, PhaseSpec(; encoding = :speed))
    @test kinds(v) == [PhaseSpec, PhaseSpec, TimeseriesSpec] && ps === pl(v, 2) && st.selected_plot[] == 2     # before the strip
    @test_throws ArgumentError SI.add_plot!(st, FieldSliceSpec())
    SI.add_plot!(st, TimeseriesSpec(; idxs = [:y]))
    @test length(st.plots) == 4
    @test_throws ArgumentError SI.add_plot!(st, PhaseSpec())
    n = length(ps.observers)
    old = SI.replace_plot!(st, 2, TimeseriesSpec())
    @test kinds(v)[2] === TimeseriesSpec && old === pl(v, 2)
    @test n > 0 && isempty(ps.observers) && ps.closed[] && SI.plot_index(ps) == 0
    cursor0 = ps.canvas.box[].version
    SI.go_to_frame!(st, 7)                                       # the replaced plot no longer listens
    @test ps.canvas.box[].version == cursor0
    # a failed plot leaves the workspace as it was
    before, blocks = kinds(v), length(v.figure.content)
    @test_throws ArgumentError SI.replace_plot!(st, 1, PhaseSpec(; idxs = (:x, :nope)))
    @test kinds(v) == before && length(v.figure.content) == blocks
    while length(st.plots) > 1
        SI.remove_plot!(st, 1)
    end
    @test st.layout === :single && st.selected_plot[] == 1 && length(v.figure.content) == 1
    @test_throws ArgumentError SI.remove_plot!(st, 1)
    @test_throws BoundsError SI.remove_plot!(st, 3)
    SI.add_plot!(st, PhaseSpec())
    @test st.layout === :grid
    SI.set_layout!(st, :stack)
    @test_throws ArgumentError SI.set_layout!(st, :single)
    close(v)
    @test isempty(st.observers) && all(p -> isempty(p.observers) && isempty(p.ui_observers), st.plots)
end

@testset "layouts: cells, heights, narrow figures" begin
    rows(c) = [first(x.rows) for x in c]
    cols(c) = [x.cols for x in c]
    c, w, _ = SI.layout_cells(:main_strip, 2)
    @test rows(c) == [1, 2] && w == [0.7, 0.3]
    c, w, _ = SI.layout_cells(:main_strip, 3)
    @test rows(c) == [1, 1, 2] && cols(c) == [1:1, 2:2, 1:2] && w[2] < w[1]
    c, _, _ = SI.layout_cells(:main_strip, 4)
    @test rows(c) == [1, 1, 2, 3] && cols(c) == [1:1, 2:2, 1:2, 1:2]
    c, _, _ = SI.layout_cells(:grid, 4)
    @test rows(c) == [1, 1, 2, 2] && cols(c) == [1:1, 2:2, 1:1, 2:2]
    for l in (:stack, :grid, :main_strip), n in 2:4
        c, w, least = SI.layout_cells(l, n; narrow = true)
        @test rows(c) == 1:n && all(==(1:1), cols(c)) && length(w) == length(least) == n
    end

    v = inspect(TestModels.lv_sol(); plots = [PhaseSpec(), PhaseSpec(), PhaseSpec(), TimeseriesSpec()])
    st = v.state
    h = st.figure_height[]
    @test h > 640 && v.figure.scene.viewport[].widths == [760, h]
    rects = [ps.slot.layoutobservables.computedbbox[] for ps in st.plots]
    px(r) = (r.origin..., (r.origin .+ r.widths)...)
    # the cells of the figure are those of the page's grid: padding, gap, and shares of the rest
    P, G = SI.FIGURE_PADDING, SI.PLOT_GAP
    @test px(rects[1])[1] ≈ P && px(rects[1])[4] ≈ h - P && px(rects[4])[2] ≈ P && px(rects[4])[3] ≈ 760 - P
    @test px(rects[2])[1] - px(rects[1])[3] ≈ G && px(rects[1])[2] - px(rects[3])[4] ≈ G
    _, w, _ = SI.layout_cells(:main_strip, 4)
    @test rects[4].widths[2] ≈ (h - 2P - 2G) * w[3] / sum(w)
    # a narrow page gets one column
    SI.Makie.resize!(v.figure.scene, 400, h)
    for _ in 1:3
        wait_ui(st)
    end
    @test st.narrow && st.figure_height[] > h
    @test all(ps -> ps.slot.layoutobservables.computedbbox[].widths[1] ≈ 400 - 2P, st.plots)
    close(v)
end

@testset "actions of the headers and the add bar" begin
    v = inspect(TestModels.lv_sol())
    st = v.state
    @test act!(st, "add:phase") == "" && kinds(v) == [PhaseSpec, PhaseSpec, TimeseriesSpec]
    @test act!(st, "type:2:timeseries") == "" && kinds(v)[2] === TimeseriesSpec
    @test act!(st, "layout:0:stack") == "" && st.layout === :stack
    act!(st, "select:3")
    @test st.selected_plot[] == 3
    act!(st, "link:1:cursor")
    @test !SI.has_link(pl(v, 1), SI.ShareCursor)
    act!(st, "link:1:cursor"); act!(st, "link:3:selection"); act!(st, "link:3:series")
    @test SI.has_link(pl(v, 1), SI.ShareCursor) && isempty(pl(v, 3).links[][2:end])
    @test occursin("needs a 2-D or 3-D field", act!(st, "add:field"))
    @test act!(st, "remove:2") == "" && length(st.plots) == 2
    close(v)

    e = inspect(TestModels.sde_rep_ens())
    st, open_ = e.state, Observable(Set{Int}())
    item!(s) = SI.item_action!(st, nothing, open_, s)
    item!("expand:2")
    @test open_[] == Set([2])
    item!("member:6")
    @test st.selection[] == SI.MemberSelection(:ens, 6)
    item!("condition:3")
    @test st.selection[] == SI.ConditionSelection(:ens, 3)
    item!("mode:1"); item!("mode:1")
    @test SI.condition_mode(st, 1) === :hidden
    item!("pin:6")
    item!("plot:pin-6:1")
    @test st.appearances[Symbol("pin-6")].plots == [2]
    item!("plot:pin-6:1")
    @test st.appearances[Symbol("pin-6")].plots === nothing
    item!("eye:pin-6")
    @test !SI.is_visible(st, Symbol("pin-6"))
    item!("unpin:pin-6")
    @test length(st.items) == 1
    # rows: every condition, the members of open ones, and what the filter leaves
    n(q; o = open_[]) = length(SI._item_rows(st, st.theme[], o, q))
    @test n("") == 1 + 3 + 4 && n("a=2"; o = Set{Int}()) == 2 && n("#9") == 1 + 1 + 4 && n("zzz") == 2
    close(e)
end

@testset "clicks far from every state select nothing; Fit shows all data again" begin
    v = inspect(TestModels.lv_sol())
    c, ps = cv(v), pl(v)
    sol = v.state.adapter.sol
    lims = c.ax.finallimits[]
    px = Float64.(Tuple(c.ax.scene.viewport[].widths))
    at(dx) = [sol.u[1][1] + dx / px[1] * lims.widths[1], sol.u[1][2]]
    @test SI.pick_at(c, ps, at(0.0)) == SI.StatePoint(:A, sol.t[1])
    @test SI.pick_at(c, ps, [lims.origin[1] - 10 * lims.widths[1], sol.u[1][2]]) isa SI.NoSelection
    for k in 1:2
        ax = cv(v, k).ax
        SI.Makie.reset_limits!(ax)
        full = ax.finallimits[]
        ax.targetlimits[] = SI.Makie.Rect2d(0, 0, 0.1, 0.1)      # what zooming does
        SI.plot_action!(v.state, "fit:$k", SI.Observables.Observable(""))
        k == 1 ? (@test ax.finallimits[] ≈ full) : (@test ax.finallimits[].widths[1] ≈ full.widths[1])
    end
    close(v)
end

@testset "idxs: names, numbers, time, expressions" begin
    @test TimeseriesSpec(; idxs = :x) == TimeseriesSpec(; idxs = [:x]) == TimeseriesSpec(; idxs = (0, :x)) == TimeseriesSpec(; idxs = [(0, :x)])
    sol = TestModels.lorenz_sol()
    a = SolutionAdapter(sol)
    @test SI.resolve_idx(a, :y) == SI.resolve_idx(a, 2) == SI.resolve_idx(a, "y")
    @test SI.resolve_idx(a, 0).kind === :independent && SI.resolve_idx(a, "x + z") == SI.resolve_idx(a, "x + z")
    @test_throws "available: " SI.resolve_idx(a, :nope)
    @test_throws "no scalar state number 9" SI.resolve_idx(a, 9)
    @test_throws SI.SafeExprError SI.resolve_idx(a, "x + nope")
    @test_throws ArgumentError SI.resolve_idx(SolutionAdapter(TestModels.heat1_sol()), "u + 1")        # a field, not a number

    v = inspect(sol; plots = [PhaseSpec(; idxs = (0, "x + z")), TimeseriesSpec(; idxs = [3, "x + z"])])
    @test SI.plot_spec(pl(v)).idxs == (0, "x + z") && SI.plot_spec(pl(v, 2)).idxs == [:z, "x + z"]
    f = cv(v).box[].data
    @test eltype(f.line) === SI.Makie.Point2f && [p[1] for p in f.line][[1, end]] ≈ [sol.t[1], sol.t[end]]
    @test length(f.line) > length(sol.t)                                        # drawn between the steps
    u = sol(Float64(f.line[100][1]))
    @test f.line[100][2] ≈ u[1] + u[3] rtol = 1.0e-3
    @test cv(v, 2).box[].data.labels == ["z", "x + z"]
    SI.go_to_frame!(v.state, 7)
    @test cv(v).marks.at[end] ≈ [sol.t[7], sol.u[7][1] + sol.u[7][3]]
    s = export_item(v.state; plot = true)                                        # the plot whose settings are open
    @test SI.script_lowers(s) && occursin("x + z; end for i in eachindex(sol.t)]", s)
    close(v)

    live = inspect(TestModels.lv_prob(), Tsit5(); plots = [TimeseriesSpec(; idxs = ["a * x", :a])])
    CommonSolve.step!(live.controller, 5)
    SI.set_parameter!(live.controller, :a, 3.0)
    CommonSolve.step!(live.controller, 5)
    la = live.state.adapter
    @test SI.symbol_series(la, cv(live).series[][1]) ≈ [p[1] * q[1] for (p, q) in zip(la.ps, la.us)]
    close(live)
    e = inspect(TestModels.lv_sweep_ens(); plots = [TimeseriesSpec(; idxs = "x + y")])
    @test SI.plot_spec(pl(e)) == TimeseriesSpec(; idxs = ["x + y"]) && isempty(pl(e).message[])
    close(e)
end

@testset "one run: a color per variable; several: a color per run" begin
    s1, s2 = TestModels.lv_sol(), solve(remake(TestModels.lv_prob(); p = [2.0, 1.0, 3.0, 1.0]), Tsit5())
    one = inspect(s1)
    f = cv(one, 2).box[].data
    @test f.n == 2 && all(p -> length(p) == 1, f.active) && SI.has_colorbar(cv(one))
    close(one)
    v = inspect(s1, s2)
    st = v.state
    f = cv(v, 2).box[].data
    @test f.n == 0 && (length.(f.active) .> 100) == [true, true, false, false, false]        # x solid, y dashed
    @test f.active_color == SI.run_color(pl(v), SI.active_item(st)) != f.others_color[1][1]
    # the phase portrait follows, without a color bar for what is a single color
    @test pl(v).encoding[].id === :auto && !SI.has_colorbar(cv(v)) && allequal(cv(v).cb_colormap[])
    SI.set_encoding!(pl(v), :time)
    @test SI.has_colorbar(cv(v)) && SI.plot_spec(pl(v)).encoding === :time
    SI.set_encoding!(pl(v), :auto)
    @test !SI.has_colorbar(cv(v))
    # alone again
    SI.set_item_visible!(st, :B, false)
    @test cv(v, 2).box[].data.n == 2 && SI.has_colorbar(cv(v))
    close(v)
end

@testset "a legend that does not fit into the header gets lines above the plot" begin
    @test SI._legend_lines(String[], 300) == 0
    @test SI._legend_lines(["x", "y"], 1000) == 0 && SI._legend_lines(["x", "y"], 360) == 1
    @test SI._legend_lines(fill("a long label of a run", 3), 360) == 3 && SI._legend_lines(fill("a long label of a run", 9), 360) == SI.MAX_LEGEND_LINES
    p = TestModels.lv_prob()
    v = inspect(solve(p, Tsit5()), solve(remake(p; p = [1.1, 1.0, 3.0, 1.0]), Tsit5()); items = [ItemSpec(:B; label = "low a")])
    st = v.state
    ax() = SI.canvas_axes(cv(v, 2))[1].layoutobservables.computedbbox[]
    gap(k) = (b = st.plots[k].slot.layoutobservables.computedbbox[]; SI.Makie.maximum(b)[2] - SI.Makie.maximum(ax())[2])
    foreach(SI._fit_legend!, st.plots)
    @test st.plots[2].legend_lines[] == 0
    wide = gap(2)
    SI.Makie.resize!(st.figure.scene, 360, 640)
    foreach(SI._fit_legend!, st.plots)
    n = st.plots[2].legend_lines[]
    @test n >= 1
    @test gap(2) ≈ wide + n * SI.LEGEND_LINE atol = 4
    close(v)
end

@testset "edits are marked on the time axis" begin
    v = inspect(TestModels.lv_prob(), Tsit5())
    ctrl, st, ps = v.controller, v.state, pl(v, 2)
    f(k = 2) = cv(v, k).box[].data.edits
    marks = only(p for p in cv(v, 2).plot.plots if p isa SI.Makie.Scatter)
    @test isempty(f()) && !marks.visible[]
    CommonSolve.step!(ctrl, 8)
    t1 = st.adapter.integ.t
    SI.set_parameter!(ctrl, :a, 1.8)
    SI.run_tool!(ctrl, cv(v), SI.PerturbStateTool(), SI.Click(SI.NoSelection(), [2.0, 0.5]))
    CommonSolve.step!(ctrl, 8)
    @test [(m.t, m.label) for m in f()] == [(Float32(t1), "a 1.5 → 1.8, (x, y) set by click")]
    @test marks.visible[] && marks.positions[][1][1] ≈ t1
    lims = cv(v, 2).ax.finallimits[]
    @test marks.positions[][1][2] < SI.Makie.maximum(lims)[2] && SI.Makie.maximum(SI.Makie.data_limits(cv(v, 2).plot))[2] ≈ maximum(p -> maximum(filter(isfinite, last.(p))), cv(v, 2).box[].data.lines[1:2])
    SI.fork!(ctrl; edits = [:b => 0.5])
    ms = f()
    @test [m.label for m in ms] == ["A: a 1.5 → 1.8, (x, y) set by click", "B: b 1.0 → 0.5"]
    @test ms[1].color == SI.run_color(ps, st.items[1]) != ms[2].color
    SI.set_item_visible!(ctrl, :A, false)
    @test length(f()) == 1 && length(marks.positions[]) == 1
    mark(t, l) = SI.EditMark(t, l, SI.NO_COLOR)
    # a label is left out where it would run into the next mark or the edge
    @test SI._labels_that_fit([mark(1.0, "one"), mark(1.1, "two"), mark(5.0, "three")], 0, 10, 400) == [false, true, true]
    @test SI._labels_that_fit([mark(9.9, "a 1.0 → 2.0")], 0, 10, 400) == [false]
    close(v)
end
