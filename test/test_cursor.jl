# The shared clock (every run finds its own frame for a time), typed selections that follow it, and
# click tools as types.
using Test
using SciMLInspector
using SciMLBase: DiscreteCallback, solve
using CommonSolve: CommonSolve
using OrdinaryDiffEqTsit5: Tsit5
const SI = SciMLInspector
using .TestModels

# --- a domain package: integer clock, tracked objects, its own tool and event -----------------

struct StepRun <: AbstractRunAdapter end
SI.frame_count(::StepRun) = 5
SI.run_times(::StepRun) = [0, 10, 20, 30, 40]
SI.time_label(::StepRun) = "MCS"
SI.inspectable_symbols(::StepRun) = [SymbolDescriptor(:n, :n, :state)]
SI.evaluate_symbol(::StepRun, ::SymbolDescriptor, i::Integer; entity = nothing) = Float64(i)
SI.domain_diagnostics(::StepRun, i::Integer; entity = nothing) = DiagnosticItem[]
SI.state_at(::StepRun, i::Integer) = [Float64(i)]
SI.is_field(::StepRun) = false
SI.problem_of(::StepRun) = nothing

struct TrackedCell <: SI.AbstractEntitySelection
    item::Symbol
    cell::Int
end
# cell 1 divides at MCS 20 (its daughter is 2), cell 3 dies at MCS 30
function SI.resolve(s::TrackedCell, a::StepRun, c::SI.AbstractCursor)
    s.cell == 1 && c.k >= 20 && return SI.Resolution(:moved, TrackedCell(s.item, 2))
    return SI.Resolution(s.cell == 3 && c.k >= 30 ? :absent : :present, s)
end
SI.selection_summary(s::TrackedCell, ::StepRun, ::SI.AbstractCursor) = "cell $(s.cell)"
SI.selection_series(s::TrackedCell, a::StepRun) = (; label = "size of cell $(s.cell)", t = Float64.(SI.run_times(a)), y = fill(2.0, 5))

struct PulseEvent <: SI.AbstractProvenanceEvent
    t::Float64
end
SI.event_label(::PulseEvent) = "pulse"
struct DoubleTool <: SI.AbstractClickTool end
struct BrokenTool <: SI.AbstractClickTool end
SI.tool_label(::DoubleTool) = "Double"
SI.tool_label(::BrokenTool) = "Broken"
SI.tool_applies(::DoubleTool, ::SI.AbstractDomainCanvas, it::SI.AbstractItem) =
    SI.frame_count(SI.run_adapter(it)) > 1 ? SI.available() : SI.unavailable("needs a started run")
function SI.apply_tool!(::DoubleTool, it::SI.LiveBranchItem, ::SI.AbstractDomainCanvas, ::SI.Click)
    integ = it.adapter.integ
    SI.edit_state!(it.adapter, 2 .* integ.u)
    return SI.ToolOutcome("doubled", PulseEvent(integ.t))
end
SI.apply_tool!(::BrokenTool, ::SI.AbstractItem, ::SI.AbstractDomainCanvas, ::SI.Click) = error("no such cell")

nmarks(v) = count(p -> !isnan(p[1]), SI.compute_phase_marks(cv(v), pl(v)).at)

# live run A with 8 steps, fork B (b = 0.5) from its end, 8 more steps on B
function forked()
    v = inspect(TestModels.lv_prob(), Tsit5())
    CommonSolve.step!(v.controller, 8)
    SI.fork!(v.controller; edits = [:b => 0.5])
    CommonSolve.step!(v.controller, 8)
    return v, SI.find_item(v.state, :A), SI.find_item(v.state, :B)
end

@testset "runs with different grids are read at the same time" begin
    v, A, B = forked()
    ctrl, st = v.controller, v.state
    CommonSolve.step!(SI.steer!(ctrl, :A), 12)
    SI.steer!(ctrl, :B)
    ta, tb = A.adapter.ts, B.adapter.ts
    t = tb[5]
    SI.go_to_time!(st, t)
    @test SI.item_frame(st, B) == 5
    ia = SI.item_frame(st, A)
    @test abs(ta[ia] - t) == minimum(abs.(ta .- t)) && ia != 5
    marks = SI.compute_phase_marks(cv(v), pl(v))
    pts, cols = marks.at, marks.at_color
    @test pts == [SI.Makie.Point2f(A.adapter.us[ia]...), SI.Makie.Point2f(B.adapter.us[5]...)]
    @test cols[2] == SI.makie_color(SI.item_color(st.appearances[:B], st.theme[])) && cols[1] == SI.makie_color(SI.item_color(st.appearances[:A], st.theme[]))
    SI.set_item_visible!(ctrl, :A, false)
    @test nmarks(v) == 1
    SI.set_item_visible!(ctrl, :A, true)

    # before the fork only the parent has a state
    SI.apply_expression!(st, "x + y")
    SI.go_to_time!(st, ta[3])
    @test SI.item_frame(st, B) === nothing && SI.item_frame(st, A) == 3 && nmarks(v) == 1
    @test occursin("B covers only t = ", st.status_text[])
    @test startswith(st.expr_status[], "x + y: no value here, B covers only")
    @test st.cursor[] == SI.TimeCursor(ta[3])                       # the clock stays where it was put
    # stepping runs through the parent and on into the fork
    SI.step_cursor!(st, 1)
    @test SI.item_frame(st, A) == 4
    for _ in 1:20
        SI.step_cursor!(st, 1)
    end
    @test SI.current_frame(st) == 9 && isempty(SI.outside_note(st))
    SI.step_cursor!(st, -1)
    @test SI.current_frame(st) == 8
    # the live slider covers both runs
    @test SI._timeline(st) == (0.0, max(ta[end], tb[end]))
    SI.go_to_time!(st, 0.0)
    @test SI._timeline_index(st) == 1
    # the keys of the slider: frames, ten at once, and both ends of the clock
    SI._clock_key!(st, "PageUp")
    ten = st.cursor[]
    SI.go_to_time!(st, 0.0)
    foreach(_ -> SI.step_cursor!(st, 1), 1:SI.PAGE_STEPS)
    @test st.cursor[] == ten != SI.TimeCursor(0.0)
    SI._clock_key!(st, "Home")
    @test st.cursor[] == SI.TimeCursor(0.0)
    SI._clock_key!(st, "ArrowRight")
    @test st.cursor[] == SI.TimeCursor(ta[2])
    SI._clock_key!(st, "End")
    @test SI.is_following(st) == (last(tb) == max(ta[end], tb[end]))
    close(v)
end

@testset "the clock follows a live run until it is moved" begin
    v = inspect(TestModels.lv_prob(), Tsit5())
    ctrl, st = v.controller, v.state
    newest() = SI.current_frame(st) == SI.frame_count(st.adapter)
    CommonSolve.step!(ctrl, 6)
    @test SI.is_following(st) && newest() && SI._timeline_index(st) == SI.TIMELINE_STOPS + 1
    SI.step_cursor!(st, 1)                                          # already at the end: still following
    @test SI.is_following(st)
    SI.go_to_frame!(st, 3)
    k = SI._timeline_index(st)
    CommonSolve.step!(ctrl, 4)
    @test !SI.is_following(st) && SI.current_frame(st) == 3
    @test SI._timeline_index(st) < k                                # same time on a longer range
    SI.follow_live!(st)
    @test newest()
    CommonSolve.step!(ctrl, 2)
    @test newest()
    # actions that change which state is looked at go back to the newest one
    for act in (
            () -> SI.checkpoint!(ctrl) isa SI.ForkPoint && (CommonSolve.step!(ctrl, 2); SI.go_to_frame!(st, 2); SI.rewind!(ctrl)),
            () -> (SI.go_to_frame!(st, 2); SI.fork!(ctrl)), () -> (SI.go_to_frame!(st, 1); SI.steer!(ctrl, :A)),
            () -> (SI.go_to_frame!(st, 2); SI.run_tool!(ctrl, cv(v), SI.PerturbStateTool(), SI.Click(SI.NoSelection(), [1.0, 2.0]))),
        )
        act()
        @test SI.is_following(st) && newest()
    end
    close(v)
end

@testset "clocks: repeated times, integer steps, reversed runs, no clock" begin
    # an event saved before and after it happens: both records have the same time
    cb = DiscreteCallback((u, t, integ) -> t == 1.0, integ -> (integ.u[1] += 1.0); save_positions = (true, true))
    sol = solve(TestModels.lv_prob(; tspan = (0.0, 2.0)), Tsit5(); callback = cb, tstops = [1.0])
    j = findfirst(==(1.0), sol.t)
    @test sol.t[j + 1] == 1.0
    v = inspect(sol)
    st = v.state
    SI.go_to_frame!(st, j - 1)
    SI.step_cursor!(st, 1)
    @test SI.current_frame(st) == j + 1
    SI.step_cursor!(st, 1)
    @test SI.current_frame(st) == j + 2
    SI.step_cursor!(st, -1); SI.step_cursor!(st, -1)
    @test SI.current_frame(st) == j - 1
    SI.go_to_frame!(st, 1); SI.step_cursor!(st, -1)
    @test SI.current_frame(st) == 1
    close(v)

    a = SolutionAdapter(TestModels.lv_sol())
    @test all(i -> SI.frame_at(a, SI.cursor_at(a, i)) == i, 1:SI.frame_count(a))
    @test SI.nearest_frame(a, SI.TimeCursor(-1.0)) == 1 && SI.nearest_frame(a, SI.TimeCursor(1.0e3)) == SI.frame_count(a)
    r = SolutionAdapter(solve(TestModels.lv_prob(; tspan = (2.0, 0.0)), Tsit5()))
    @test all(i -> SI.frame_at(r, SI.cursor_at(r, i)) == i, 1:SI.frame_count(r))
    @test SI.nearest_frame(r, SI.TimeCursor(-1.0)) == SI.frame_count(r) && SI.nearest_frame(r, SI.TimeCursor(9.0)) == 1

    s = inspect(StepRun(); plots = [TimeseriesSpec()])
    SI.go_to_time!(s.state, 21.4)
    @test s.state.cursor[] == SI.StepCursor(20) && SI.current_frame(s.state) == 3
    SI.handle_click!(pl(s), [30.2, 0.0])
    @test s.state.selection[] == SI.StatePoint(:A, 30.0) && s.state.selection_status[] === :present
    close(s)
    m = inspect((; a = 1.0, b = -2.0))
    @test m.state.cursor[] isa SI.NoCursor && SI.current_frame(m.state) == 1
    SI.handle_click!(pl(m), [2.1, 0.0])
    @test m.state.selection[] == SI.MetricSelection(:A, :b) && m.state.selection_text[] == "b = -2.0"
    close(m)
end

@testset "states of any visible run can be selected" begin
    v, A, B = forked()
    st = v.state
    SI.handle_click!(pl(v), Float64.(A.adapter.us[4]))       # a point only A passes through
    @test st.selection[] == SI.StatePoint(:A, A.adapter.ts[4])
    @test SI.is_following(st)                                       # a click does not stop a followed run
    @test startswith(st.selection_text[], "A · t = ") && st.selection_status[] === :present
    @test only(SI.compute_phase_marks(cv(v), pl(v)).selected) == SI.Makie.Point2f(A.adapter.us[4]...)
    SI.steer!(v.controller, :A)                                     # a state stays with the run it belongs to
    @test st.selection[].item === :A
    SI.go_to_frame!(st, 2)
    SI.handle_click!(pl(v), Float64.(A.adapter.us[5]))       # not following: the clock goes there
    @test SI.current_frame(st) == 5
    txt = st.selection_text[]
    SI.go_to_frame!(st, 1)
    @test st.selection_text[] == txt                                # a state at a fixed time
    SI.select!(st, SI.NoSelection())
    @test st.selection_text[] == SI.PICK_HINT && st.selection_status[] === :none
    @test_throws ArgumentError SI.select!(st, SI.ItemSelection(:Z))
    # the state is gone once the run is restarted
    SI.select!(st, SI.StatePoint(:A, A.adapter.ts[end]))
    SI.run_tool!(v.controller, cv(v), SI.SetInitialConditionTool(), SI.Click(SI.NoSelection(), [0.7, 0.9]))
    @test st.selection_status[] === :absent && occursin("no data", st.selection_text[])
    close(v)
end

@testset "a selected site: mark, series, encodings, slices, forks" begin
    v = inspect(TestModels.heat2_sol())
    st, c, sol = v.state, cv(v), v.state.adapter.sol
    @test length(cv(v, 2).box[].data.selected) == 1                  # nothing selected
    SI.handle_click!(pl(v), [3.0, 4.0])
    @test only(SI._site_mark(c, pl(v))) == SI.Makie.Point2f(3, 4)
    @test last.(cv(v, 2).box[].data.selected) ≈ [Float32(u[3, 4]) for u in sol.u]
    SI.handle_click!(pl(v, 2), [sol.t[5], 0.0])                  # the strip moves the clock and keeps the site
    @test SI.current_frame(st) == 5 && st.selection[] == SI.SiteSelection(:A, (3, 4))
    enc = only(filter(e -> e.id === :delta_t0, SI.available_encodings(c, st.adapter)))
    SI.set_encoding!(pl(v), enc)
    @test endswith(st.selection_text[], "$(enc.label) = $(SI._fmt(sol.u[5][3, 4] - sol.u[1][3, 4]))")
    SI.set_encoding!(pl(v), first(SI.available_encodings(c, st.adapter)))
    @test !occursin(enc.label, st.selection_text[])
    @test SI.pick_at(c, pl(v), [-3.0, 4.0]) isa SI.NoSelection
    close(v)

    w = inspect(TestModels.heat3_sol())
    SI.handle_click!(pl(w), [3.0, 4.0])
    k = cv(w).slice_index
    @test w.state.selection[] == SI.SiteSelection(:A, (3, 4, k))
    SI.set_slice!(cv(w), pl(w), 3, k + 1)
    @test isnan(only(SI._site_mark(cv(w), pl(w)))[1])          # not in this slice
    close(w)

    f = inspect(TestModels.heat2_prob(), Tsit5())
    CommonSolve.step!(f.controller, 3)
    SI.handle_click!(pl(f), [3.0, 4.0])
    CommonSolve.step!(f.controller, 1)
    @test length(cv(f, 2).box[].data.selected) == 5 && occursin("t = $(SI._fmt(f.state.adapter.ts[end]))", f.state.selection_text[])
    SI.fork!(f.controller)
    @test f.state.selection[] == SI.SiteSelection(:B, (3, 4))       # the same site of the steered run
    CommonSolve.step!(f.controller, 2)
    SI.go_to_time!(f.state, 0.0)
    @test f.state.selection_status[] === :absent && occursin("B covers only", cv(f).ax.title[])
    close(f)
end

@testset "tracked objects move and disappear with the clock" begin
    v = inspect(StepRun(); plots = [TimeseriesSpec()])
    st, a = v.state, v.state.adapter
    SI.select!(st, TrackedCell(:A, 1))
    @test st.selection_text[] == "cell 1" && st.selection_status[] === :present
    @test length(cv(v).box[].data.selected) == 5
    SI.go_to_frame!(st, 4)
    @test st.selection_text[] == "cell 2" && st.selection_status[] === :moved
    SI.go_to_frame!(st, 1)
    @test st.selection_text[] == "cell 1"                           # the original selection is kept
    SI.select!(st, TrackedCell(:A, 3))
    SI.go_to_frame!(st, 5)
    @test st.selection_status[] === :absent
    close(v)
end

@testset "tools say when they do not apply; plugin tools log their events" begin
    v = inspect(TestModels.lorenz_prob(), Tsit5())
    ctrl, st, c = v.controller, v.state, cv(v)
    CommonSolve.step!(ctrl, 3)
    u = copy(SI.active_integ(ctrl).u)
    click = SI.Click(SI.NoSelection(), [1.0, 2.0])
    out = SI.run_tool!(ctrl, c, SI.PerturbStateTool(), click)
    @test !out.applied && occursin("needs a 2D projection", out.message) && SI.active_integ(ctrl).u == u
    @test isempty(SI.provenance(SI.active_item(st)).events)
    seen = st.view_version[]
    SI.set_projection!(c, pl(v), first(filter(o -> length(o) == 2, c.projection_options)))
    @test st.view_version[] > seen && SI.tool_applies(SI.PerturbStateTool(), c, SI.active_item(st)).ok
    @test SI.run_tool!(ctrl, c, SI.PerturbStateTool(), click).applied
    close(v)

    w = inspect(TestModels.lv_prob(), Tsit5())
    ctrl, st = w.controller, w.state
    @test SI.run_tool!(ctrl, cv(w), DoubleTool(), click).message == "Double needs a started run"
    CommonSolve.step!(ctrl, 3)
    u = copy(SI.active_integ(ctrl).u)
    @test SI.run_tool!(ctrl, cv(w), DoubleTool(), click).applied
    @test SI.active_integ(ctrl).u == 2 .* u && only(SI.provenance(SI.active_item(st)).events) isa PulseEvent
    @test SI.item_faithfulness(SI.active_item(st)).level === SI.FromTime      # no exporter for it
    n = st.data_version[]
    @test_throws ErrorException SI.run_tool!(ctrl, cv(w), BrokenTool(), click)
    @test st.data_version[] == n && !islocked(ctrl.lock)
    # nothing is offered on saved runs
    s = inspect(TestModels.lv_sol())
    @test SI.available_tools(cv(s), s.state.adapter) == [SI.InspectTool()]
    @test s.state.on_click === nothing
    foreach(close, (w, s))
end
