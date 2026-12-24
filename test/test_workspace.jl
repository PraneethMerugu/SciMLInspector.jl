# Workspaces as data and as code: round trips, exported scripts, what a view remembers, several saved runs.

using Test
using SciMLInspector
using CommonSolve: CommonSolve
using SciMLBase: SciMLBase, remake, solve
using OrdinaryDiffEqTsit5: Tsit5
using CairoMakie: CairoMakie
const SI = SciMLInspector
using .TestModels

ws(v) = SI.workspace_spec(v.state)
# run code the way a user would, with the inputs it names
function run_code(code; inputs...)
    m = Module(:WorkspaceCode)
    Core.eval(m, :(using SciMLInspector))
    foreach(((k, x),) -> Core.eval(m, :($k = $x)), pairs(inputs))
    return Base.include_string(m, code)
end
two_runs() = (p = TestModels.lv_prob(); (solve(p, Tsit5()), solve(remake(p; p = [1.1, 1.0, 3.0, 1.0], tspan = (0.0, 7.0)), Tsit5())))

@testset "workspace specs check what they are given" begin
    P, T = PhaseSpec(), TimeseriesSpec()
    for bad in (
            () -> SI.WorkspaceSpec([P]; own = [2 => (; cursor = 1.0)]), () -> SI.WorkspaceSpec([P]; own = [1 => (; time = 1.0)]),
            () -> SI.WorkspaceSpec([P]; own = [1 => (; selection = :A)]), () -> SI.WorkspaceSpec([P]; items = [ItemSpec(:A), ItemSpec(:A)]),
            () -> SI.WorkspaceSpec([P]; items = [ItemSpec(:B; plots = [2])]), () -> SI.WorkspaceSpec([P]; cursor = NaN),
            () -> ItemSpec(0), () -> ItemSpec(:A; color = "red"), () -> ItemSpec(:A; color = 0),
            () -> inspect(TestModels.lv_sol(); canvas = nothing), () -> inspect(TestModels.lv_sol(); items = [ItemSpec(:B)]),
            () -> inspect(TestModels.lv_sol(); expression = "x +"), () -> inspect(TestModels.lv_sol(); expression = "zz"),
            () -> inspect(TestModels.lv_sol(); selection = SI.StatePoint(:B, 1.0)), () -> inspect(TestModels.lv_prob(), Tsit5(); items = [ItemSpec(:B; label = "x")]),
        )
        @test_throws ArgumentError bad()
    end
    @test ItemSpec("B") == ItemSpec(:B) && hash(ItemSpec(9)) == hash(ItemSpec(9)) && repr(ItemSpec(9; color = 2)) == "ItemSpec(9; color = 2)"
    w = SI.WorkspaceSpec([P, T]; own = [1 => (; cursor = 2)])
    @test w.own == [1 => (; cursor = 2.0)] && w.links == [[SI.ShareSelection()], SI.default_links(T)]
    # changing a copy: other plots do not inherit layout, links or own values
    @test SI.WorkspaceSpec(SI.WorkspaceSpec([P, T]); plots = [P, P]) == SI.WorkspaceSpec([P, P])
    @test SI.WorkspaceSpec(w; cursor = 3) == SI.WorkspaceSpec([P, T]; own = [1 => (; cursor = 2)], cursor = 3)
    @test SI.WorkspaceSpec(w; plots = [P]) == SI.WorkspaceSpec([P])
    v = inspect(TestModels.lv_sol(); layout = :stack, cursor = 4.0)      # the default plots, arranged differently
    @test ws(v).layout === :stack && length(v.state.plots) == 2
    @test SI.current_time(v.state) ≈ 4 atol = 0.5
    close(v)
end

@testset "a saved run: the arrangement as code opens the same view" begin
    sol = TestModels.heat2_sol()
    v = inspect(sol; plots = [FieldSliceSpec(), FieldSliceSpec(; encoding = :gradient), TimeseriesSpec()])
    st = v.state
    @test SI.workspace_code(v) == "inspect(sol; plots = [FieldSliceSpec(), FieldSliceSpec(; encoding = :gradient), TimeseriesSpec()])"
    SI.apply_expression!(st, "u > u_mean")
    SI.set_encoding!(pl(v, 1), :expr)
    SI.go_to_frame!(st, 4)
    SI.set_link!(pl(v, 2), SI.ShareCursor(), false)
    SI.set_link!(pl(v, 2), SI.ShareSelection(), false)
    SI.go_to_frame!(st, 7)
    SI.select!(st, SI.SiteSelection(:A, (3, 5)))
    SI.select!(pl(v, 2), SI.SiteSelection(:A, (7, 8)))
    SI.set_link!(pl(v, 3), SI.SelectionAsSeries(), false)
    SI.set_layout!(st, :stack)
    w = ws(v)
    @test eval(Meta.parse(repr(w))) == w
    r = run_code(SI.workspace_code(v); sol)
    @test ws(r) == w
    @test SI.current_frame(r.state) == 7 && SI.current_frame(pl(r, 2)) == 4 && pl(r, 2).selection[] == SI.SiteSelection(:A, (7, 8))
    @test cv(r, 2).box[].data.values == cv(v, 2).box[].data.values && cv(r, 1).box[].data.values == cv(v, 1).box[].data.values
    @test ws(inspect(sol; workspace = w)) == w && ws(inspect(sol; workspace = w, cursor = 0.4)).cursor == 0.4
    # back to what the view was opened with; what is selected stays
    SI.reset_plots!(r.state)
    @test ws(r) == w
    SI.reset_plots!(st)
    @test [p.kind for p in st.plots] == [FieldSliceSpec, FieldSliceSpec, TimeseriesSpec] && st.layout === :main_strip && all(ps -> isempty(SI.own_values(ps)), st.plots)
    @test st.selection[] == SI.SiteSelection(:A, (3, 5)) && length(v.figure.content) == length(r.figure.content)
    foreach(close, (v, r))
end

@testset "several saved runs in one view" begin
    a, b = two_runs()
    v = inspect(a, b; items = [ItemSpec(:B; label = "low a")])
    st = v.state
    @test [SI.item_label(it) for it in st.items] == ["A", "low a"] && st.active_item[] === :A && v.controller === nothing
    @test length(cv(v).box[].data.others) > length(b.t)                  # drawn through its interpolant, like the active run
    # one clock: each run at its own frame, and only where it has data
    SI.go_to_time!(st, 6.0)
    markers() = length(SI.compute_phase_marks(cv(v), pl(v)).at)
    @test markers() == 2
    SI.go_to_time!(st, 9.0)
    @test markers() == 1
    SI.activate_run!(st, :B)
    @test st.adapter.sol === b && occursin("low a covers only t = 0", st.status_text[])
    @test occursin("a = 1.1  (A: 1.5)", SI._saved_parameters(st, SI.parameter_descriptors(st.adapter)))
    SI.go_to_time!(st, 6.0)
    r = run_code(SI.workspace_code(v); sol_A = a, sol_B = b)
    @test ws(r) == ws(v) && r.state.active_item[] === :B && SI.item_label(r.state.items[2]) == "low a"
    @test occursin("item low a", export_item(st))
    # a script that computes both and opens them
    code = export_workspace(v)
    @test SI.script_lowers(code) && occursin("Expects `prob` as inspected", code)
    e = run_code(code; prob = TestModels.lv_prob())
    @test ws(e) == ws(v)
    @test SI.find_item(e.state, :A).adapter.sol.u[end] == a.u[end] && SI.find_item(e.state, :B).adapter.sol.u[end] == b.u[end]
    # another model needs a name of its own
    f!(du, u, p, t) = (du[1] = p[1] * u[1]; du[2] = -u[2]; nothing)
    other = solve(SciMLBase.ODEProblem(SciMLBase.ODEFunction(f!; sys = a.prob.f.sys), [1.0, 1.0], (0.0, 1.0), copy(a.prob.p)), Tsit5())
    @test occursin("Expects `prob`, `prob_B`", export_workspace(inspect(a, other)))
    @test_throws "different quantities" inspect(a, TestModels.lorenz_sol())
    @test_throws "cannot be shown together" inspect(TestModels.heat1_sol(), a)
    foreach(close, (v, r, e))
end

@testset "a live view: as a new live run, and with its forks as saved runs" begin
    v = inspect(TestModels.lv_prob(), Tsit5(); plots = [PhaseSpec(; encoding = :speed), TimeseriesSpec(; idxs = [:x])], init_kwargs = (; abstol = 1.0e-9, reltol = 1.0e-9))
    st = v.state
    CommonSolve.step!(v.controller, 20)
    SI.fork!(v.controller; edits = [:b => 0.5])
    CommonSolve.step!(v.controller, 6)
    SI.set_item_visible!(v.controller, :A, false)
    @test SI.workspace_code(v) == "inspect(\n    prob, Tsit5();\n    init_kwargs = (; abstol = 1.0e-9, reltol = 1.0e-9),\n    plots = [PhaseSpec(; idxs = (:x, :y), encoding = :speed), TimeseriesSpec(; idxs = [:x])],\n)"
    code = export_workspace(v)
    @test SI.script_lowers(code) && occursin("# To steer a new live run", code)
    r = run_code(code; prob = TestModels.lv_prob())
    @test [SI.item_id(it) for it in r.state.items] == [:A, :B] && r.state.active_item[] === :B && !SI.is_visible(r.state, :A)
    @test SI.current_time(r.state) ≈ SI.current_time(st)
    @test r.state.adapter.sol(SI.current_time(st)) ≈ st.adapter.us[end] rtol = 1.0e-6
    @test ws(r).plots == ws(v).plots
    foreach(close, (v, r))
    # `sol_A` inside a run's block is not the global of the same name
    @test occursin("sol_B = let", code) && occursin("    sol_A = solve", code)
end

@testset "an ensemble: pins, conditions and settings" begin
    ens = TestModels.sde_rep_ens()
    v = inspect(ens; plots = [ParameterMapSpec(; metric = "x + y", reduce = :max), CompareSpec(), TimeseriesSpec()])
    st = v.state
    SI.pin!(st, 9); SI.pin!(st, 2)
    SI.set_plot_option!(pl(v, 2); with = Symbol("pin-9"))
    SI.set_item_plots!(st, Symbol("pin-2"), [3])
    SI.set_condition_mode!(st, 2, :mean)
    SI.select!(st, SI.ConditionSelection(:ens, 3))
    r = run_code(SI.workspace_code(v); ens)
    @test ws(r) == ws(v) && cv(r, 2).b == 9 && SI.condition_mode(r.state, 2) === :mean
    e = run_code(export_workspace(v); ens)
    @test ws(e) == ws(v)
    @test_throws BoundsError inspect(ens; items = [ItemSpec(99)])
    foreach(close, (v, r, e))
    # metrics are exported with their values
    s = inspect((; alpha = 1.0, beta = 2.0))
    m = run_code(export_workspace(s))
    @test m.state.adapter.values == [1.0, 2.0] && ws(m) == ws(s)
    foreach(close, (s, m))
end

@testset "a new page opens the way the view was left" begin
    v = inspect(TestModels.lv_sol())
    SI.add_plot!(v.state, PhaseSpec(; encoding = :speed))
    SI.go_to_frame!(v.state, 9)
    v.state.theme[] = SI.InspectorTheme(:light)
    p = v.build()
    @test SI.workspace_spec(p.state) == ws(v) && p.state.theme[].name === :light && p.state !== v.state
    # each page has its own state; the page used last is remembered
    SI.remove_plot!(p.state, 1)
    @test length(v.state.plots) == 3
    q = v.build()
    @test SI.workspace_spec(q.state) == SI.workspace_spec(p.state)
    # "Reset" goes to what the code asked for
    SI.reset_plots!(q.state)
    @test [ps.kind for ps in q.state.plots] == [PhaseSpec, TimeseriesSpec] && q.state.plots[1].encoding[].id === :auto
    foreach(x -> SI.close_state!(x.state), (p, q)); close(v)

    # a live run starts over, in the same arrangement
    l = inspect(TestModels.lv_prob(), Tsit5())
    CommonSolve.step!(l.controller, 5)
    SI.fork!(l.controller)
    SI.set_item_visible!(l.controller, :A, false)
    SI.set_encoding!(pl(l), :speed)
    p = l.build()
    @test length(p.state.items) == 1 && SI.is_following(p.state) && p.state.plots[1].encoding[].id === :speed
    close(p.controller); close(l)
end

@testset "a notebook cell that runs again keeps the arrangement" begin
    cleanups = Any[]
    ctx(cell) = (; notebook = "nb", docid = "d1", cell = () -> cell, cleanup = f -> push!(cleanups, f))
    cell(f, id) = task_local_storage(f, :slate_ctx, ctx(id))
    rerun() = (fs = copy(cleanups); empty!(cleanups); foreach(f -> f(), fs))
    sol = TestModels.lv_sol()
    v = cell(() -> inspect(sol), "c1")
    SI.add_plot!(v.state, PhaseSpec(; encoding = :speed))
    SI.go_to_time!(v.state, 5.0)
    left = ws(v)
    rerun()
    @test !isopen(v)
    # new data, same code
    v = cell(() -> inspect(two_runs()[2]), "c1")
    @test ws(v).plots == left.plots
    @test SI.current_time(v.state) ≈ 5 atol = 0.5
    # another cell, and other code in this cell, start fresh
    @test length(cell(() -> inspect(sol), "c2").state.plots) == 2
    rerun()
    v = cell(() -> inspect(sol; plots = [TimeseriesSpec()]), "c1")
    @test length(v.state.plots) == 1
    rerun()
    # an arrangement that does not fit the new input is dropped
    v = cell(() -> inspect(TestModels.heat2_sol()), "c3")
    SI.add_plot!(v.state, FieldSliceSpec())
    rerun()
    v = cell(() -> inspect(sol), "c3")
    @test [ps.kind for ps in v.state.plots] == [PhaseSpec, TimeseriesSpec]
    rerun()
    # two views in one cell do not mix
    v1, v2 = cell(() -> inspect(sol), "c4"), cell(() -> inspect(sol), "c4")
    SI.add_plot!(v2.state, TimeseriesSpec())
    rerun()
    v1, v2 = cell(() -> inspect(sol), "c4"), cell(() -> inspect(sol), "c4")
    @test length(v1.state.plots) == 2 && length(v2.state.plots) == 3
    # an ensemble with fewer members keeps the pins it still has
    ens = TestModels.lv_sweep_ens()
    e = cell(() -> inspect(ens), "c5")
    SI.pin!(e.state, 2); SI.pin!(e.state, 11); SI.select!(e.state, SI.MemberSelection(:ens, 12))
    rerun()
    e = cell(() -> inspect(ens.u[1:6]), "c5")
    @test [SI.item_id(it) for it in e.state.items] == [:ens, Symbol("pin-2")] && e.state.selection[] == SI.MemberSelection(:ens, 1)
    rerun()
    @test all(==(0), values(SI._CELL_VIEWS))
    empty!(SI._CELL_WORKSPACES)
end

@testset "snapshots show every plot, without touching the page" begin
    a, b = two_runs()
    v = inspect(a, b; plots = [PhaseSpec(), PhaseSpec(; encoding = :speed), TimeseriesSpec()], active = :B)
    n, spec = length(v.figure.content), ws(v)
    st = SI._static_session(v.state, SI.InspectorTheme(:light), (900, 600))
    @test SI.workspace_spec(st) == spec && st.figure !== v.figure && st.figure.scene.viewport[].widths == [900, 600]
    label = only(x for x in st.figure.content if x isa SI.Makie.Label && occursin("x", string(x.text[])))
    @test label isa SI.Makie.Label && count(x -> x isa SI.Makie.Label, st.figure.content) == 3        # run A is named in each plot
    SI.close_state!(st)
    s = static_snapshot(v; theme = :light, size = (900, 600))
    @test length(s.png) > 20_000 && occursin("<svg", s.svg)
    @test s.png != static_snapshot(v; formats = (:png,)).png
    @test length(v.figure.content) == n && ws(v) == spec && v.state.theme[].name === :dark
    close(v)
    # while following a live run with a fork
    l = inspect(TestModels.lv_prob(), Tsit5())
    CommonSolve.step!(l.controller, 5); SI.fork!(l.controller); CommonSolve.step!(l.controller, 5)
    @test length(static_snapshot(l; formats = (:png,)).png) > 10_000
    close(l)
end

@testset "an opened view describes its active run" begin
    a = SI.SciMLBase.solve(TestModels.lv_prob(), Tsit5())
    b = SI.SciMLBase.solve(SI.SciMLBase.remake(TestModels.lv_prob(); p = [2.5, 1.0, 3.0, 1.0]), Tsit5())
    @assert length(a.t) != length(b.t)
    v = inspect(a, b; active = :B)
    @test occursin("/$(length(b.t))", v.state.status_text[]) && any(d -> occursin("$(b.stats.nf)", d.message), v.state.diagnostics[])
    close(v)
end

@testset "a time plot of the selected site alone" begin
    v = inspect(TestModels.heat2_sol(); plots = [FieldSliceSpec(), TimeseriesSpec(; idxs = Symbol[])])
    st = v.state
    c = st.plots[2].canvas
    @test isempty(c.series[]) && ("Only the selection", SI.SymbolDescriptor[]) in SI._series_options(st.adapter, false)
    SI.select!(st, SI.SiteSelection(:A, (3, 4)))
    f = c.box[].data
    @test all(SI._is_empty, f.lines) && !SI._is_empty(f.selected)
    @test SI.workspace_spec(st).plots[2].idxs == []
    close(v)
end

@testset "the code of a workspace names public types only" begin
    for T in (SI.AbstractSelection, SI.AbstractLinkRule, SI.AbstractPlotSpec), n in names(SI; all = true)
        isdefined(SI, n) && (S = getfield(SI, n)) isa Type && S <: T && isconcretetype(Base.unwrap_unionall(S)) || continue
        @test Base.ispublic(SI, n)
    end
end
