# A domain package outside the inspector: the cell model in plugin_fixture/ adds a run type with a step clock, a
# selection, a plot, a click tool, an event, a fork rule and an exporter, through public names only.
using Test
using SciMLInspector
using CairoMakie: CairoMakie
using CommonSolve: CommonSolve
const SI = SciMLInspector
using .TestModels: cv, pl

const CELL_FIXTURE = joinpath(@__DIR__, "plugin_fixture", "CellFixture.jl")
isdefined(Main, :CellFixture) || Base.include(Main, CELL_FIXTURE)
using Main.CellFixture

# Names of SciMLInspector a file uses, as `SciMLInspector.x`, through an alias, or imported by name.
function inspector_names(ex, aliases = Set([:SciMLInspector]), found = Set{Symbol}())
    ex isa Expr || return found
    if ex.head === :const && Meta.isexpr(ex.args[1], :(=), 2) && ex.args[1].args[2] in aliases
        push!(aliases, ex.args[1].args[1])
    elseif ex.head === :. && length(ex.args) == 2 && ex.args[1] in aliases && ex.args[2] isa QuoteNode
        push!(found, ex.args[2].value)
    elseif ex.head in (:using, :import)
        for a in ex.args
            Meta.isexpr(a, :as) && a.args[1] == Expr(:., :SciMLInspector) && push!(aliases, a.args[2])
            Meta.isexpr(a, :(:)) && a.args[1] == Expr(:., :SciMLInspector) || continue
            foreach(x -> push!(found, last((Meta.isexpr(x, :as) ? x.args[1] : x).args)), a.args[2:end])
        end
    end
    foreach(x -> inspector_names(x, aliases, found), ex.args)
    return found
end

# Runs exported code as a user would who has the fixture as a package.
function run_plugin_script(script, prob = nothing)
    m = Module(:Script)
    Core.eval(m, :(const CellFixture = $CellFixture))
    Core.eval(m, :(prob = $prob))
    Base.include_string(m, replace(script, r"^using (CellFixture|Main)$"m => "using .CellFixture"))
    return m
end

cell_run(; kwargs...) = CommonSolve.solve(CellProblem(; kwargs...), CellMC())
live_cells() = inspect(CellProblem(), CellMC(); plots = [LatticeSpec(), TimeseriesSpec()])
site_of(u, c) = Float64.(Tuple(findfirst(==(c), u)))
alive(u) = sort!(setdiff(u, 0))

@testset "the fixture uses public, documented names only" begin
    used = inspector_names(Meta.parseall(read(CELL_FIXTURE, String)))
    @test length(used) > 40
    @test filter(n -> !Base.ispublic(SciMLInspector, n), used) == Set{Symbol}()
    @test isempty(Base.Docs.undocumented_names(SciMLInspector))
    # the check itself
    bad = inspector_names(Meta.parseall("using SciMLInspector: _fmt, inspect\nconst S = SciMLInspector\nS._lit(1); SciMLInspector.MAX_PLOTS"))
    @test bad == Set([:_fmt, :inspect, :_lit, :MAX_PLOTS])
    lines = countlines(CELL_FIXTURE)
    @test lines <= 250
end

@testset "a plugin run opens with its own plot, clock and quantities" begin
    run = cell_run()
    v = inspect(run)
    st = v.state
    @test [ps.kind for ps in st.plots] == [LatticeSpec, TimeseriesSpec] && st.layout === :main_strip
    @test st.cursor[] == SI.StepCursor(0) && startswith(st.status_text[], "MCS = 0")
    SI.go_to_time!(st, 7.2)
    @test st.cursor[] == SI.StepCursor(7) && pl(v).cursor[] == SI.StepCursor(7)
    @test isequal(vec(cv(v).cells[3][]), [c == 0 ? NaN32 : Float32(count(==(c), run.u[8])) for c in vec(run.u[8])])
    SI.apply_expression!(st, "cells * volume")
    @test isempty(st.expr_error[]) && SI.evaluate_expr(st.adapter, st.compiled_expr, 8) ≈ count(!iszero, run.u[8])
    @test any(d -> d.label == "cells" && d.message == "4 of 4 at the start", st.diagnostics[])
    @test occursin("division volume = 14.0", SI._saved_parameters(st, filter(d -> d.kind === :parameter, SI.inspectable_symbols(st.adapter))))
    # encoding, legend, theme
    @test [n for (_, n, _) in SI.legend_items(cv(v), pl(v))] == ["1 site", "7 sites", "13 sites or more"]
    SI.go_to_frame!(st, 20)
    SI.set_encoding!(pl(v), :origin)
    @test Set(filter(!isnan, cv(v).cells[3][])) == Set([0.0f0, 1.0f0]) && SI.plot_spec(pl(v)) == LatticeSpec(; encoding = :origin)
    @test [n for (_, n, _) in SI.legend_items(cv(v), pl(v))] == ["founder", "daughter"]
    bg = cv(v).ax.backgroundcolor[]
    st.theme[] = SI.InspectorTheme(:light)
    @test cv(v).ax.backgroundcolor[] != bg && cv(v).marks.color[] == SI.pick_color(st.theme[])
    # plots come and go like built-in ones
    SI.remove_plot!(st, 1)
    SI.add_plot!(st, LatticeSpec())
    @test [ps.kind for ps in st.plots] == [TimeseriesSpec, LatticeSpec]
    close(v)
end

# Only the methods of step 1 of docs/src/extending.md: every later step is optional.
struct PlainRun <: AbstractRunAdapter end
SI.frame_count(::PlainRun) = 6
SI.run_times(::PlainRun) = 0:5
SI.inspectable_symbols(::PlainRun) = [SymbolDescriptor(:n, identity, :observed), SymbolDescriptor(:m, abs2, :observed)]
SI.evaluate_symbol(::PlainRun, d::SymbolDescriptor, i::Integer; entity = nothing) = d.key(i)

@testset "an adapter with the required methods only" begin
    v = inspect(PlainRun())
    st = v.state
    @test [ps.kind for ps in st.plots] == [PhaseSpec, TimeseriesSpec] && st.cursor[] == SI.StepCursor(0)
    SI.apply_expression!(st, "n + m")
    SI.go_to_time!(st, 3)
    @test st.expr_status[] == "n + m = 20.0" && isempty(st.expr_error[])
    SI.handle_click!(pl(v), [2.0, 4.0])
    @test st.selection[] == SI.StatePoint(:A, 1.0) && SI.current_frame(st) == 2
    @test occursin("no exporter for PlainRun", export_item(st)) && occursin("Expects `sol_A`", export_workspace(v))
    @test SI.item_faithfulness(SI.active_item(st)).level === SI.NotReproducible
    @test length(static_snapshot(v; formats = (:png,)).png) > 10_000
    close(v)
end

@testset "a followed cell: clicks, division, loss, its series" begin
    run = cell_run()
    v = inspect(run)
    st = v.state
    @test st.selection_text[] == "Click a cell to follow it"
    SI.handle_click!(pl(v), [site_of(run.u[1], 4)...])
    @test st.selection[] == CellSelection(:A, 4) && st.selection_status[] === :present && st.selection_text[] == "A · cell 4 · 4 sites"
    @test length(cv(v).marks[1][]) == 4
    # the time plot draws its volume, with a break where it is gone; a click there moves the clock of both plots
    series = cv(v, 2).box[].data.selected
    @test series[1][2] == 4 && any(p -> isnan(p[2]), series)
    SI.handle_click!(pl(v, 2), [9.0, 0.0])
    @test st.cursor[] == SI.StepCursor(9) && st.selection[] == CellSelection(:A, 4)
    @test length(cv(v).marks[1][]) == count(==(4), run.u[10]) > 4
    born = findfirst(u -> 8 in u, run.u)
    SI.go_to_frame!(st, born)
    @test st.selection_status[] === :moved && startswith(st.selection_text[], "A · cell 8")
    @test length(cv(v).marks[1][]) == count(==(8), run.u[born])
    # cell 6 leaves the lattice
    gone = findfirst(u -> !(6 in u), run.u)
    @test gone !== nothing && !any(u -> 12 in u, run.u)
    SI.select!(st, CellSelection(:A, 6))
    SI.go_to_frame!(st, gone)
    @test st.selection_status[] === :absent && isempty(cv(v).marks[1][]) && occursin("not on the lattice", st.selection_text[])
    SI.go_to_frame!(st, gone - 1)
    @test st.selection_status[] === :present
    # between the cells there is nothing to pick
    @test SI.pick_at(cv(v), pl(v), [-3.0, 2.0]) == SI.NoSelection()
    # an unlinked lattice keeps its own time
    SI.set_link!(pl(v), SI.ShareCursor(), false)
    SI.go_to_frame!(st, 1)
    @test pl(v).cursor[] == SI.StepCursor(gone - 2)
    close(v)
end

@testset "arrangements with a plugin plot and selection: code, reload, several runs" begin
    run = cell_run()
    v = inspect(run; plots = [LatticeSpec(; encoding = :origin), TimeseriesSpec(; idxs = [:volume])], cursor = 30, selection = CellSelection(:A, 9))
    st = v.state
    code = SI.workspace_code(v)
    @test occursin("LatticeSpec(; encoding = :origin)", code)
    m = Module(:Reopen)
    Core.eval(m, :(using SciMLInspector; using Main.CellFixture; run = $run))
    w = Core.eval(m, Meta.parse(code))
    @test SI.workspace_spec(w.state) == SI.workspace_spec(st) && w.state.cursor[] == SI.StepCursor(30)
    close(w)
    # the next page opens as this one was left, also when the selected cell is born later than the first frame
    SI.go_to_time!(st, 32)
    parts = v.build()
    @test SI.workspace_spec(parts.state) == SI.workspace_spec(st) && parts.state.selection[] == CellSelection(:A, 9)
    SI.close_state!(parts.state)
    close(v)

    # two runs of the model on one clock
    b = inspect(run, cell_run(; divide = 10, tspan = (0, 30)); items = [ItemSpec(:B; label = "small cells")])
    @test [SI.item_label(it) for it in b.state.items] == ["A", "small cells"]
    SI.select!(b.state, CellSelection(:A, 4))
    SI.activate_run!(b.state, :B)
    @test b.state.selection[] == CellSelection(:B, 4)
    SI.go_to_time!(b.state, 35)
    @test occursin("small cells covers only MCS = 0.0 to 30.0", cv(b).ax.title[])
    close(b)
    @test_throws ArgumentError inspect(CellFixture.CellAdapter(run), SolutionAdapter(TestModels.lv_sol()))
end

@testset "exports of a plugin run recompute it" begin
    run = cell_run()
    v = inspect(run; cursor = 12)
    script = export_item(v.state)
    @test occursin("Reproduces the inspected run: Exact", script) && occursin("DataAspect", script) && SI.script_lowers(script)
    m = run_plugin_script(export_item(v.state; plot = false), CellProblem())
    @test m.sol.u == run.u && m.sol.t[m.i_cursor] == 12
    @test SI.item_faithfulness(SI.active_item(v.state)).level === SI.Exact
    m = run_plugin_script(export_workspace(v), CellProblem())
    @test m.sol_A.u == run.u
    close(v)
    s = inspect(run; cursor = 25, selection = CellSelection(:A, 8))
    snap = static_snapshot(s; theme = :light, size = (700, 600))
    @test length(snap.png) > 10_000 && occursin("<svg", snap.svg)
    close(s)
end

@testset "a live plugin run: tool, event without exporter, forks" begin
    v = live_cells()
    ctrl, st = v.controller, v.state
    CommonSolve.step!(ctrl, 12)
    reference = cell_run()
    integ = SI.run_adapter(SI.active_item(st)).integ
    @test integ.u == reference.u[13]
    @test SI.item_faithfulness(SI.active_item(st)).level === SI.Exact
    m = run_plugin_script(export_item(st; plot = false), CellProblem())
    @test m.sol.u == reference.u

    # an edited parameter is replayed by a callback in the exported script
    w = live_cells()
    CommonSolve.step!(w.controller, 6)
    SI.set_parameter!(w.controller, :divide, 9)
    CommonSolve.step!(w.controller, 10)
    @test SI.item_faithfulness(SI.active_item(w.state)).level === SI.Exact
    m = run_plugin_script(export_item(w.state; plot = false), CellProblem())
    @test m.sol.u[1:17] == [SI.state_at(w.state.adapter, i) for i in 1:17] != reference.u[1:17]
    close(w)

    # the tool removes the clicked cell, and says when there is none
    @test SI.available_tools(cv(v), st.adapter) == [SI.InspectTool(), RemoveCellTool()]
    pl(v).tool[] = RemoveCellTool()
    SI.handle_click!(pl(v), [0.0, 0.0])
    @test ctrl.last_error[] == "Click a cell that is alive now"
    SI.handle_click!(pl(v), [site_of(integ.u, 5)...])
    @test alive(integ.u) == [4, 6, 7] && ctrl.message[] == "Removed cell 5" && isempty(ctrl.last_error[])
    @test alive(SI.state_at(st.adapter, 13)) == [4, 6, 7] && alive(SI.state_at(st.adapter, 12)) == [4, 5, 6, 7]
    CommonSolve.step!(ctrl, 8)
    A = SI.active_item(st)
    @test occursin("removed cell 5 at t = 12", SI.item_source_line(A))
    f = SI.item_faithfulness(A)
    @test f.level === SI.FromTime && f.from_t == 12.0 && any(contains("removed cell 5"), f.caveats)
    script = export_item(st; plot = false)
    @test occursin("Reproduces the inspected run: From t = 12.0", script)
    m = run_plugin_script(script, CellProblem())
    @test first(m.sol.t) == 12 && m.sol.u[1:9] == [SI.state_at(st.adapter, i) for i in 13:21]

    # fork with another division volume; the parent is untouched
    rule = SI.fork_rule(A)
    @test rule isa CellFixture.CellForkRule && SI.can_fork(ctrl).ok
    B = SI.fork!(ctrl; edits = [:divide => 9])
    CommonSolve.step!(ctrl, 5)
    @test SI.run_adapter(B).integ.p.divide == 9.0 && integ.p.divide == 14.0 && integ.t == 20 && SI.run_adapter(B).integ.t == 25
    @test occursin("B", cv(v).ax.title[]) == false
    SI.go_to_time!(st, 3)
    @test occursin("B covers only", cv(v).ax.title[])
    m = run_plugin_script(export_workspace(v), CellProblem())
    @test m.sol_B.u[1:6] == [SI.state_at(SI.run_adapter(B), i) for i in 1:6]
    # rewind and edits of the parameter work on it too
    SI.steer!(ctrl, :A)
    SI.checkpoint!(ctrl)
    SI.set_parameter!(ctrl, :divide, 8)
    CommonSolve.step!(ctrl, 3)
    SI.rewind!(ctrl)
    integ = SI.active_integ(ctrl)
    @test integ.t == 20 && integ.p.divide == 14.0
    # the rule's own reason: nothing left to continue
    for c in alive(integ.u)
        SI.run_tool!(ctrl, cv(v), RemoveCellTool(), SI.Click(CellSelection(:A, c), [0.0, 0.0]))
    end
    @test SI.can_fork(ctrl).reason == "no cells are left"
    @test_throws "no cells are left" SI.fork!(ctrl)
    close(v)
end
