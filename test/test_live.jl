using Test
using SciMLInspector
using SciMLBase: SciMLBase, ODEProblem, ContinuousCallback, DiscreteCallback, init
using Observables: Observable, on
using CommonSolve: CommonSolve
using OrdinaryDiffEqTsit5: Tsit5
using OrdinaryDiffEqRosenbrock: Rodas5P
using StochasticDiffEq: SOSRI
const SI = SciMLInspector
using .TestModels

isdefined(@__MODULE__, :run_script) || include(joinpath(@__DIR__, "export_sandbox.jl"))

live(prob = TestModels.lv_prob(); kw...) = inspect(prob, Tsit5(); kw...)

@testset "step with stride, finished state" begin
    v = live(TestModels.lv_prob(; tspan = (0.0, 0.5)); stride = 3)
    ctrl = v.controller
    @test ctrl.status[] === :paused
    CommonSolve.step!(ctrl)
    @test SI.frame_count(v.state.adapter) == 4
    @test SI.current_frame(v.state) == 4 && SI.is_following(v.state)
    @test_throws ArgumentError CommonSolve.step!(ctrl, 0)
    for _ in 1:200
        CommonSolve.step!(ctrl, 5)
        ctrl.status[] === :finished && break
    end
    @test ctrl.status[] === :finished
    @test SI.active_integ(ctrl).t ≈ 0.5
    n = SI.frame_count(v.state.adapter)
    CommonSolve.step!(ctrl)
    @test SI.frame_count(v.state.adapter) == n
    @test occursin("finished", ctrl.message[])
    SI.play!(ctrl)
    @test !ctrl.running[]
    close(v)
end

@testset "play/pause loop without a browser" begin
    v = live()
    ctrl = v.controller
    SI.play!(ctrl)
    @test ctrl.status[] === :running
    t0 = time()
    while SI.frame_count(v.state.adapter) < 6 && time() - t0 < 20
        sleep(0.05)
    end
    SI.pause!(ctrl)
    n = SI.frame_count(v.state.adapter)
    @test n >= 6
    @test ctrl.status[] === :paused
    sleep(0.2)
    @test SI.frame_count(v.state.adapter) <= n + 1   # at most one in-flight step after pause
    close(v)
    @test ctrl.closed[]
end

@testset "watchpoints halt deterministically on false→true" begin
    v = live()
    ctrl = v.controller
    @test SI.set_watch!(ctrl, "x > 2") !== nothing
    @test ctrl.watch_status[] == "Watching: x > 2"
    for _ in 1:500
        CommonSolve.step!(ctrl, 7)   # stride > 1 must still stop at the exact step
        ctrl.status[] === :breakpoint && break
    end
    @test ctrl.status[] === :breakpoint
    integ = SI.active_integ(ctrl)
    @test integ.u[1] > 2
    @test startswith(ctrl.watch_status[], "Breakpoint @ t=")
    # reference: a fresh integrator stepped one step at a time
    ref = init(TestModels.lv_prob(), Tsit5())
    prev = ref.u[1] > 2
    while true
        CommonSolve.step!(ref)
        now = ref.u[1] > 2
        (now && !prev) && break
        prev = now
    end
    @test ref.t == integ.t
    # already-true condition does not fire immediately
    SI.set_watch!(ctrl, "x > 0")
    @test occursin("currently true", ctrl.watch_status[])
    CommonSolve.step!(ctrl)
    @test ctrl.status[] !== :breakpoint
    # errors are reported, not thrown
    @test SI.set_watch!(ctrl, "x >") === nothing
    @test occursin("Parse error", ctrl.watch_error[])
    @test SI.set_watch!(ctrl, "nope > 1") === nothing
    @test occursin("Unknown name", ctrl.watch_error[])
    @test SI.set_watch!(ctrl, "") === nothing
    @test ctrl.watch === nothing && ctrl.watch_error[] == ""
    # a bare number is not a condition
    @test SI.set_watch!(ctrl, "x") === nothing
    @test occursin("true or false", ctrl.watch_error[]) && ctrl.watch === nothing
    close(v)
end

@testset "tunable parameters" begin
    v = live()
    ctrl = v.controller
    SI.set_parameter!(ctrl, :a, 2.5)
    @test SI.active_integ(ctrl).p[1] == 2.5            # SII setp on a symbolic system
    @test v.state.adapter.ps[end][1] == 2.5     # current frame reflects the new value
    @test_throws ArgumentError SI.set_parameter!(ctrl, :nope, 1.0)
    @test_throws ArgumentError SI.set_parameter!(ctrl, :a, Inf)
    close(v)

    vp = live(TestModels.lv_plain_prob())
    SI.set_parameter!(vp.controller, Symbol("p[2]"), 0.5)
    @test SI.active_integ(vp.controller).p == [1.5, 0.5, 3.0, 1.0]
    close(vp)

    vn = live(TestModels.lv_nt_prob())
    SI.set_parameter!(vn.controller, :c, 2.0)
    @test SI.active_integ(vn.controller).p == (a = 1.5, b = 1.0, c = 2.0, d = 1.0)
    CommonSolve.step!(vn.controller, 3)
    @test vn.controller.status[] === :paused
    close(vn)
end

@testset "checkpoint, rewind, fork, steering another item" begin
    v = live()
    ctrl, st = v.controller, v.state
    a = st.adapter
    CommonSolve.step!(ctrl, 10)
    ck = SI.checkpoint!(ctrl)
    n_ck = SI.frame_count(a)
    drawn(n) = (n - 1) * SI.STEP_POINTS + 1                 # points on the curve of n frames
    @test ck.parent === :A && occursin("Checkpoint saved", ctrl.message[])
    SI.set_parameter!(ctrl, :a, 3.0)
    CommonSolve.step!(ctrl, 10)
    @test SI.frame_count(a) == n_ck + 10
    SI.rewind!(ctrl)
    integ = SI.active_integ(ctrl)
    @test integ.t == ck.t
    @test integ.u == ck.u
    @test integ.p[1] == 1.5
    @test SI.frame_count(a) == n_ck
    @test a.ts[end] == ck.t

    b = SI.fork!(ctrl; point = ck)
    @test [SI.item_id(it) for it in st.items] == [:A, :B] && st.active_item[] === :B
    @test SI.active_item(st) === b && st.adapter === b.adapter !== a
    @test b.adapter.integ.t == ck.t && b.adapter.integ.u == ck.u
    SI.set_parameter!(ctrl, :b, 0.2)
    CommonSolve.step!(ctrl, 15)
    @test SI.frame_count(st.adapter) == 16
    @test a.integ.p[2] == 1.0                 # item A unaffected
    # A stays visible: drawn in its own color in both plots, until hidden
    f = cv(v).box[].data
    @test length(f.others) == drawn(n_ck) + 1 && length(f.others_color) == length(f.others)
    @test f.others_color[1] == SI.makie_color(SI.item_color(st.appearances[:A], st.theme[]))
    @test f.others[1] == SI.Makie.Point2f(1, 1)
    # in the time plot each variable of the other run has its own line pattern
    @test length.(cv(v, 2).box[].data.others) == [drawn(n_ck) + 1, drawn(n_ck) + 1, 1, 1, 1]
    @test last.(cv(v, 2).box[].data.others[2][1:1]) == [1.0f0] && allunique(first.(SI.RUN_PATTERNS))
    legend(k) = [t for (_, t, _) in SI.legend_items(cv(v, k), pl(v, k))]
    @test legend(1) == ["B", "A"]
    @test legend(2) == ["B", "A", "—— x   – – y"]
    SI.set_item_visible!(ctrl, :A, false)
    @test length(cv(v).box[].data.others) == 1 && all(==(1), length.(cv(v, 2).box[].data.others))
    @test isempty(legend(1)) && legend(2) == ["x", "y"]
    SI.set_item_visible!(ctrl, :A, true)
    @test length(cv(v).box[].data.others) == drawn(n_ck) + 1
    SI.steer!(ctrl, :A)
    @test st.active_item[] === :A && st.adapter === a && SI.frame_count(a) == n_ck
    @test length(cv(v).box[].data.others) == drawn(16) + 1        # now B is the other item
    @test SI.is_visible(st, :A)
    @test_throws ArgumentError SI.steer!(ctrl, :Z)
    st.theme[] = SI.InspectorTheme(:light)
    @test cv(v).box[].data.others_color[1] == SI.makie_color(SI.item_color(st.appearances[:B], st.theme[]))
    close(v)
end

@testset "fork with edits; no limit on the number of items" begin
    v = live()
    ctrl, st = v.controller, v.state
    CommonSolve.step!(ctrl, 5)
    before = SI.fork_point(st.adapter; id = :A)
    b = SI.fork!(ctrl; edits = [:b => 0.5, :x => 2.0])
    @test b.adapter.integ.p == [1.5, 0.5, 3.0, 1.0] && b.adapter.integ.u[1] == 2.0
    @test all(it -> it.checkpoint === it.origin, st.items)     # a fork starts with its own start as checkpoint
    @test b.checkpoint.parent === :B && b.checkpoint.t == before.t && b.checkpoint.p == [1.5, 0.5, 3.0, 1.0]
    @test SI.source_label(SI.provenance(b).source) ==
        "forked from A at t = $(SI._fmt(before.t)) · b 1.0 → 0.5 · x $(SI._fmt(before.u[1])) → 2.0"
    @test_throws ArgumentError SI.fork!(ctrl; edits = [:nope => 1.0])
    @test length(st.items) == 2
    for _ in 1:8
        SI.fork!(ctrl)
    end
    @test length(st.items) == 10 && SI.item_id(st.items[end]) === :J
    append!(st.items, [SI.SolutionItem(Symbol("x", k), st.adapter) for k in 1:16])
    @test SI._next_item_id(st) === :AA
    close(v)
end

@testset "computed colors follow the steered item" begin
    v = live()
    ctrl, st = v.controller, v.state
    speed = only(filter(e -> e.id === :speed, SI.available_encodings(cv(v), st.adapter)))
    SI.set_encoding!(pl(v), speed)
    CommonSolve.step!(ctrl, 6)
    ca = copy(pl(v).channels[:speed])
    SI.fork!(ctrl; edits = [:x => 3.0], point = SI.fork_point(st.adapter; id = :A))
    CommonSolve.step!(ctrl, 6)                                # same number of frames as A
    @test length(pl(v).channels[:speed]) == length(ca) && pl(v).channels[:speed] != ca
    SI.steer!(ctrl, :A)
    @test pl(v).channels[:speed] == ca
    close(v)
end

@testset "event log: edits, rewind, restart" begin
    v = live()
    ctrl, st = v.controller, v.state
    evs() = SI.provenance(SI.active_item(st)).events
    CommonSolve.step!(ctrl, 4)
    for x in 1.1:0.1:2.0                                      # a dragged slider is one edit
        SI.set_parameter!(ctrl, :b, x)
    end
    @test length(evs()) == 1 && SI.event_label(evs()[1]) == "b 1.0 → 2.0"
    @test occursin("from code · b 1.0 → 2.0 at t = ", SI.item_source_line(SI.active_item(st)))
    CommonSolve.step!(ctrl, 2)
    ck = SI.checkpoint!(ctrl)
    SI.set_parameter!(ctrl, :a, 0.5)                          # same time as the checkpoint, but after it
    SI.run_tool!(ctrl, cv(v), SI.PerturbStateTool(), SI.Click(SI.NoSelection(), [2.0, 0.5]))
    @test length(evs()) == 3 && evs()[3] isa SI.StateEdit && evs()[3].new == [2.0, 0.5]
    SI.rewind!(ctrl)
    @test length(evs()) == 1 && SI.active_integ(ctrl).p[1] == 1.5
    # a restart from the start keeps the current parameters as part of the start
    SI.run_tool!(ctrl, cv(v), SI.SetInitialConditionTool(), SI.Click(SI.NoSelection(), [0.7, 0.9]))
    @test [SI.event_time(e) for e in evs()] == [0.0, 0.0]
    CommonSolve.step!(ctrl, 3)
    # the checkpoint belongs to the run before the restart: none of the new frames are mixed in
    SI.rewind!(ctrl)
    @test st.adapter.ts == [ck.t] && length(evs()) == 1
    close(v)

    t = live(; max_history = 5)
    CommonSolve.step!(t.controller, 12)
    tevs = SI.provenance(SI.active_item(t.state)).events
    @test only(tevs) isa SI.HistoryTrimmed && tevs[1].t == t.state.adapter.ts[1]
    @test any(d -> d.label == "history", t.state.diagnostics[])
    close(t)
end

@testset "stochastic runs: seeds and badges" begin
    v = inspect(TestModels.sde_prob(), SOSRI())
    ctrl, st = v.controller, v.state
    A = SI.active_item(st)
    @test A.provenance.start.seed !== nothing && SI.item_faithfulness(A).level === SI.Exact
    CommonSolve.step!(ctrl, 5)
    SI.checkpoint!(ctrl)
    b = SI.fork!(ctrl)
    @test b.provenance.start.seed == b.adapter.integ.sol.seed != A.provenance.start.seed
    @test SI.item_faithfulness(b).level === SI.SameDistribution
    SI.steer!(ctrl, :A)
    SI.rewind!(ctrl)                                          # A restarts with other noise
    @test SI.item_faithfulness(A).level === SI.SameDistribution
    @test SI.event_label(only(A.provenance.events)) == "rewind"
    close(v)
end

@testset "click tools" begin
    v = live()
    ctrl = v.controller
    c = cv(v)
    @test SI.available_tools(c, v.state.adapter) == [SI.InspectTool(), SI.PerturbStateTool(), SI.SetInitialConditionTool()]
    CommonSolve.step!(ctrl, 5)
    out = SI.run_tool!(ctrl, c, SI.PerturbStateTool(), SI.Click(SI.NoSelection(), [2.0, 0.5]))
    @test out.applied && occursin("Perturbed", out.message) && ctrl.message[] == out.message
    @test SI.active_integ(ctrl).u == [2.0, 0.5]
    out = SI.run_tool!(ctrl, c, SI.SetInitialConditionTool(), SI.Click(SI.NoSelection(), [0.7, 0.9]))
    @test occursin("Restarted", out.message)
    @test SI.active_integ(ctrl).t == 0.0
    @test SI.frame_count(v.state.adapter) == 1
    @test SI.active_integ(ctrl).u == [0.7, 0.9]
    # a click goes to the active tool; it changes the run, not the selection
    pl(v).tool[] = SI.PerturbStateTool()
    SI.handle_click!(pl(v), [1.1, 1.2])
    @test SI.active_integ(ctrl).u == [1.1, 1.2]
    @test occursin("Perturbed", ctrl.message[]) && v.state.selection[] isa SI.NoSelection
    close(v)

    f = live(TestModels.heat2_prob())
    @test cv(f) isa SI.FieldSliceCanvas
    u0 = copy(SI.active_integ(f.controller).u)
    SI.run_tool!(f.controller, cv(f), SI.PulseSiteTool(), SI.Click(SI.SiteSelection(:A, (3, 4)), [3.0, 4.0]))
    @test SI.active_integ(f.controller).u[3, 4] > u0[3, 4]
    close(f)
end

@testset "inspect(integrator) and inspect(prob) entry points" begin
    integ = init(TestModels.lv_prob(), Tsit5())
    v = inspect(integ)
    @test v.controller isa LiveController
    p2 = v.build()                                   # second session gets a deep copy
    @test SI.active_integ(p2.controller) !== integ
    close(p2.controller)
    CommonSolve.step!(v.controller)
    @test integ.t > 0
    close(v)
    @test_throws ArgumentError inspect(ODEProblem((u, p, t) -> -u, 1.0, (0.0, 1.0)); init_kwargs = (; nonsense = 1))
end

@testset "steering never mutates the caller's problem or other sessions" begin
    prob = TestModels.lv_prob()
    p0 = copy(prob.p)
    v = live(prob)
    SI.set_parameter!(v.controller, :b, 9.0)
    CommonSolve.step!(v.controller, 3)
    @test prob.p == p0
    # a second session (new browser tab) starts from the caller's values, not the steered ones
    parts = v.build()
    db = only(filter(d -> d.name === :b, SI.inspectable_symbols(parts.state.adapter)))
    @test SI.current_parameter(parts.controller, db) == p0[2]
    SI.set_parameter!(parts.controller, :b, 4.0)
    @test SI.current_parameter(v.controller, only(filter(d -> d.name === :b, SI.inspectable_symbols(v.state.adapter)))) == 9.0
    @test prob.p == p0
    close(parts.controller)
    close(v)
end

@testset "rewind, fork and steering re-publish parameters (widgets and host controls follow)" begin
    v = live()
    ctrl = v.controller
    da = only(filter(d -> d.name === :a, SI.inspectable_symbols(v.state.adapter)))
    host = Observable{Any}(1.5)
    written = Tuple{Symbol, Float64}[]
    binds = [SI.ParamBinding(:a, :a, host)]
    SI.attach_bindings!((; controller = ctrl, state = v.state), (; binds, set_bind = (n, x) -> (push!(written, (n, x)); host[] = x)))   # a host echoes writes
    seen = Int[]
    on(n -> push!(seen, n), ctrl.param_version)
    CommonSolve.step!(ctrl, 2)
    ck = SI.checkpoint!(ctrl)
    SI.set_parameter!(ctrl, da, 3.0)
    @test SI.current_parameter(ctrl, da) == 3.0
    SI.rewind!(ctrl)                                 # checkpoint had a = 1.5
    @test SI.current_parameter(ctrl, da) == 1.5
    @test (:a, 1.5) in written                       # host control told about the rewind
    SI.set_parameter!(ctrl, da, 3.0)
    SI.fork!(ctrl; point = ck)                # the checkpoint had a = 1.5
    @test SI.current_parameter(ctrl, da) == 1.5
    SI.set_parameter!(ctrl, da, 4.0)
    SI.steer!(ctrl, :A)
    @test SI.current_parameter(ctrl, da) == 3.0
    @test length(seen) >= 6
    close(v)
end

@testset "fork from a finished run is refused with a clear message" begin
    v = live(TestModels.lv_prob(; tspan = (0.0, 0.3)))
    ctrl = v.controller
    for _ in 1:100
        ctrl.status[] === :finished && break
        CommonSolve.step!(ctrl, 5)
    end
    @test ctrl.status[] === :finished
    err = try
        SI.fork!(ctrl); nothing
    catch e
        e
    end
    @test err isa ArgumentError && occursin("finished", err.msg)
    @test length(v.state.items) == 1
    close(v)
end

@testset "slider range follows extreme entries and recovers" begin
    r = SI._param_range(1.5)
    @test first(r) == 0 && last(r) == 3.76 && all(x -> x == round(x; digits = 2), r) && length(r) == 189
    @test 1.37 in SI._param_range(1.37) && 1.38 in SI._param_range(1.37)      # round steps, and the value itself
    big = SI._fit_range(r, 1.0e6)
    @test last(big) >= 1.0e6
    wider = SI._fit_range(r, 5.0)                     # a typed value outside extends the range, with some room
    @test first(wider) == first(r) && last(wider) == 6.25 && length(wider) == 126
    @test extrema(SI._fit_range(r, -2.0)) == (-2.5, 3.8)
    back = SI._fit_range(big, 1.5)                    # recentred, not stuck at 0..2.5e6
    @test last(back) == 3.76
    @test SI._fit_range(r, 2.0) === r                 # in range at a useful resolution: unchanged
    @test first(SI._param_range(-2.0)) == -5.0
end

@testset "checkpoints belong to their run" begin
    v = live()
    ctrl, st = v.controller, v.state
    CommonSolve.step!(ctrl, 5)
    ck = SI.checkpoint!(ctrl)
    CommonSolve.step!(ctrl, 5)
    b = SI.fork!(ctrl)                                       # from the current state, not from the checkpoint
    @test b.adapter.ts[1] == st.items[1].adapter.ts[end] > ck.t
    CommonSolve.step!(ctrl, 4)
    # without a checkpoint of its own, B goes back to its start: nothing happens to A
    na = SI.frame_count(st.items[1].adapter)
    SI.rewind!(ctrl)
    @test endswith(ctrl.message[], "; dropped 4 steps") && isempty(ctrl.last_error[]) && st.active_item[] === :B
    @test SI.frame_count(st.items[1].adapter) == na && SI.frame_count(b.adapter) == 1 && b.adapter.integ.t == b.origin.t
    CommonSolve.step!(ctrl, 4)
    SI.checkpoint!(ctrl)
    SI.set_parameter!(ctrl, :b, 0.4)
    CommonSolve.step!(ctrl, 3)
    SI.rewind!(ctrl)
    @test SI.frame_count(b.adapter) == 5 && SI.frame_count(st.items[1].adapter) == na
    @test endswith(ctrl.message[], "; dropped 3 steps and 1 edit")
    SI.rewind!(ctrl)
    @test !occursin("dropped", ctrl.message[])
    SI.steer!(ctrl, :A)
    @test SI.steered_item(ctrl).checkpoint === ck
    SI.rewind!(ctrl)
    @test SI.active_integ(ctrl).t == ck.t && endswith(ctrl.message[], "; dropped 5 steps")
    close(v)
end

@testset "a finished run can be restarted, rewound and forked" begin
    v = live()
    ctrl, st = v.controller, v.state
    A = SI.active_item(st)
    finish!() = (CommonSolve.step!(ctrl, 1000); ctrl.status[] === :finished)
    @test SI._play_label(ctrl) == "Play"
    SI.run_tool!(ctrl, cv(v), SI.SetInitialConditionTool(), SI.Click(SI.NoSelection(), [0.7, 0.9]))
    CommonSolve.step!(ctrl, 5)
    SI.set_parameter!(ctrl, :a, 1.8)
    SI.run_tool!(ctrl, cv(v), SI.PerturbStateTool(), SI.Click(SI.NoSelection(), [2.0, 0.5]))
    @test finish!() && SI._play_label(ctrl) == "Restart"
    SI.play!(ctrl)
    @test occursin("Restart", ctrl.message[]) && occursin("Rewind", ctrl.message[]) && ctrl.status[] === :finished
    SI.restart!(ctrl)
    # the same start with the current parameters; what was done to the state later is gone
    a = A.adapter
    @test a.ts == [0.0] && a.integ.t == 0.0 && a.integ.u == [0.7, 0.9] && a.integ.p[1] == 1.8 && ctrl.status[] === :paused
    @test [SI.event_label(e) for e in A.provenance.events] == ["a 1.5 → 1.8", "(x, y) set by click"]
    @test finish!()
    ref = SciMLBase.solve(SciMLBase.remake(TestModels.lv_prob(); u0 = [0.7, 0.9], p = [1.8, 1.0, 3.0, 1.0]), Tsit5())
    @test a.integ.u ≈ ref.u[end]
    b = SI.fork!(ctrl; point = A.checkpoint, edits = [:b => 0.5])
    @test b.adapter.ts == [0.0] && b.adapter.integ.p == [1.5, 0.5, 3.0, 1.0]
    SI.steer!(ctrl, :A)
    SI.rewind!(ctrl)                                         # the first checkpoint is the run as it was opened
    @test a.ts == [0.0] && a.integ.u == [1.0, 1.0] && a.integ.p[1] == 1.5 && isempty(A.provenance.events)
    close(v)

    blow = SciMLBase.ODEProblem((u, p, t) -> p[1] .* u .^ 2, [1.0], (0.0, 5.0), [1.0])      # no solution past t = 1
    f = inspect(blow, Tsit5(); init_kwargs = (; maxiters = 200))
    CommonSolve.step!(f.controller, 10_000)
    @test f.controller.status[] === :error && SI._play_label(f.controller) == "Restart"
    SI.set_parameter!(f.controller, only(d.name for d in SI.inspectable_symbols(f.state.adapter) if d.kind === :parameter), 0.1)
    SI.restart!(f.controller)
    CommonSolve.step!(f.controller, 10_000)
    @test f.controller.status[] === :finished && isempty(f.controller.last_error[])
    close(f)
end

@testset "runs can be renamed and removed" begin
    v = live()
    ctrl, st = v.controller, v.state
    act!(s) = SI.item_action!(st, ctrl, Observable(Set{Int}()), s)
    CommonSolve.step!(ctrl, 5)
    b = SI.fork!(ctrl; edits = [:b => 0.5])
    CommonSolve.step!(ctrl, 3)
    c = SI.fork!(ctrl; edits = [:a => 2.0])
    CommonSolve.step!(ctrl, 3)
    act!("rename:B: weak predation: 0.5 ")                    # a name may hold a colon
    @test SI.item_label(b) == "weak predation: 0.5" && SI.item_id(b) === :B
    @test "weak predation: 0.5" in [t for (_, t, _) in SI.legend_items(cv(v), pl(v))]
    @test_throws "another run is called" act!("rename:C:weak predation: 0.5")
    @test_throws "another run is called" act!("rename:C:A")
    act!("rename:A:base"); act!("rename:A:")
    @test SI.item_label(st.items[1]) == "A"
    SI.select!(st, SI.StatePoint(:B, b.adapter.ts[2]))
    @test_throws "active run" act!("remove:C")
    act!("remove:B")                                          # C came from it
    @test [SI.item_id(it) for it in st.items] == [:A, :C] && st.selection[] isa SI.NoSelection && !haskey(st.appearances, :B)
    code = export_item(st; plot = false)                      # the record of C holds all it needs
    @test SI.script_lowers(code) && occursin("b = 0.5", code) && occursin("a = 2.0", code)
    d = SI.fork!(ctrl)
    @test SI.item_id(d) === :D                                # the letter of a removed run is not used again
    @test allunique(ap.color for ap in values(st.appearances))
    act!("rename:D:last")
    w = SI.export_workspace(st)                               # inspect(sol_A, sol_C, sol_D) calls them A, B, C
    @test SI.script_lowers(w) && occursin(r"inspect\(\s*sol_A, sol_C, sol_D", w)
    @test occursin("active = :C", w) && occursin(r"ItemSpec\(:B; label = \"C\"", w) && occursin(r"ItemSpec\(:C; label = \"last\"", w)
    close(v)
    n = inspect(TestModels.lv_prob(), Tsit5(); items = [ItemSpec(:A; label = "base")])
    @test SI.item_label(n.state.items[1]) == "base" && SI.workspace_spec(n.state).items == [ItemSpec(:A; label = "base")]
    close(n)
end

@testset "live curves follow the solver between steps and break where the state is changed" begin
    v = live()
    ctrl, a = v.controller, v.state.adapter
    ref = SciMLBase.solve(TestModels.lv_prob(), Tsit5())     # the same steps, with dense output
    CommonSolve.step!(ctrl, 6)
    g = SI.dense_columns(a, cv(v).projection)
    @test isempty(g.gaps) && length(g.t) == 6 * SI.STEP_POINTS + 1
    @test a.ts == ref.t[1:7] && all(k -> g.cols[1][k] ≈ ref(g.t[k])[1] && g.cols[2][k] ≈ ref(g.t[k])[2], eachindex(g.t))
    @test all(t -> t in g.t, a.ts)                            # saved frames stay on the curve
    @test SI.frame_count(a) == 7 && SI.symbol_series(a, cv(v).projection[1]) == [u[1] for u in a.us]

    # a click moves the state: the curve ends in the old state and goes on from the new one
    old = copy(a.us[end])
    SI.run_tool!(ctrl, cv(v), SI.PerturbStateTool(), SI.Click(SI.NoSelection(), [2.0, 0.5]))
    CommonSolve.step!(ctrl, 2)
    g = SI.dense_columns(a, cv(v).projection)
    k = only(g.gaps)
    @test [c[k - 1] for c in g.cols] == old && isnan(g.cols[1][k]) && [c[k + 1] for c in g.cols] == [2.0, 0.5]
    @test g.t[k - 1] == g.t[k + 1] == a.ts[7]
    @test count(p -> isnan(p[1]), cv(v).box[].data.line) == 1
    @test count(p -> isnan(p[2]), cv(v, 2).box[].data.lines[1]) == 1
    # a parameter edit does not move the state, but what depends on the parameter jumps
    SI.set_parameter!(ctrl, :a, 2.5)
    CommonSolve.step!(ctrl, 1)
    @test length(SI.dense_columns(a, cv(v).projection).gaps) == 1
    SI.apply_expression!(v.state, "a * x")
    ex = SI.expr_curve(v.state)
    @test length(ex.gaps) == 2 && ex.y[ex.gaps[2] + 1] ≈ ex.y[ex.gaps[2] - 1] * 2.5 / 1.5
    # thinning keeps the breaks
    ys = [k in (77, 4001) ? NaN : sin(k) for k in 1:5000]
    @test all(in(SI.series_indices(ys; maxn = 100)), (76, 77, 78, 4000, 4001, 4002))
    # the drawn curve of another run breaks as well
    SI.fork!(ctrl)
    @test count(p -> isnan(p[1]), cv(v).box[].data.others) == 2     # the break and the end of the curve
    close(v)

    f = live(TestModels.heat2_prob())                        # fields: no states between steps, but the break
    CommonSolve.step!(f.controller, 3)
    s = SI.SiteSelection(:A, (3, 4))
    SI.run_tool!(f.controller, cv(f), SI.PulseSiteTool(), SI.Click(s, [3.0, 4.0]))
    CommonSolve.step!(f.controller, 2)
    ser = SI.selection_series(s, f.state.adapter)
    @test length(ser.t) == 6 + 2 && isnan(ser.y[only(ser.gaps)])
    close(f)

    n = live(TestModels.lv_prob(; tspan = (0.0, 1.0e4)))      # a long run: fewer points per step, frames stay on the curve
    CommonSolve.step!(n.controller, 400)
    na = n.state.adapter
    g = SI.dense_columns(na, cv(n).projection)
    @test length(g.t) == 400 * 4 + 1 && g.t[1:4:end] == na.ts && g.cols[1][1:4:end] == [u[1] for u in na.us]
    CommonSolve.step!(n.controller, 1600)
    @test SI.dense_columns(na, cv(n).projection).t == na.ts
    close(n)

    t = live(; max_history = 5)                              # a full history gives the same values as a fresh read
    SI.dense_columns(t.state.adapter, cv(t).projection)
    CommonSolve.step!(t.controller, 9)
    ta = t.state.adapter
    kept = SI.dense_columns(ta, cv(t).projection)
    empty!(ta.step_cache); empty!(ta.series_cache)
    @test isequal(kept, SI.dense_columns(ta, cv(t).projection)) && length(kept.t) == 4 * SI.STEP_POINTS + 1
    close(t)
end

@testset "callbacks: the curve ends in the state before the jump ($(nameof(typeof(alg))))" for alg in (Tsit5(), Rodas5P())
    cb = ContinuousCallback((u, t, i) -> t - 1.0, i -> (i.u[1] += 0.5))
    ref = SciMLBase.solve(TestModels.lv_prob(), alg; abstol = 1.0e-10, reltol = 1.0e-10)
    v = inspect(TestModels.lv_prob(), alg; init_kwargs = (; callback = cb, abstol = 1.0e-8, reltol = 1.0e-8))
    while SI.active_integ(v.controller).t < 1.2
        CommonSolve.step!(v.controller)
    end
    g = SI.dense_columns(v.state.adapter, cv(v).projection)
    k = only(g.gaps)
    @test g.t[k] ≈ 1.0 && g.cols[1][k + 1] ≈ g.cols[1][k - 1] + 0.5
    @test all(j -> isapprox(g.cols[1][j], ref(g.t[j])[1]; rtol = 1.0e-3), 1:(k - 1))
    close(v)
end

@testset "drawing between the steps does not change the run" begin
    prob = TestModels.lv_prob()
    v = inspect(prob, Rodas5P())
    plain = init(prob, Rodas5P(); save_everystep = false)
    for _ in 1:20
        CommonSolve.step!(plain); CommonSolve.step!(v.controller)
    end
    i = SI.active_integ(v.controller)
    @test i.u == plain.u && i.t == plain.t && i.stats.nf == plain.stats.nf
    @test i.opts.calck && !occursin("calck", SI.export_item(v.state; plot = false))
    ref = SciMLBase.solve(prob, Rodas5P(); abstol = 1.0e-10, reltol = 1.0e-10)
    g = SI.dense_columns(v.state.adapter, cv(v).projection)
    @test maximum(k -> abs(g.cols[1][k] - ref(g.t[k])[1]), eachindex(g.t)) < 0.05
    close(v)
end

@testset "parameters changed by a callback" begin
    halve = DiscreteCallback((u, t, i) -> t == 5.0, i -> (i.p[1] = 0.5))
    v = live(TestModels.lv_prob(); init_kwargs = (; callback = halve, tstops = [5.0]))
    ctrl, a = v.controller, v.state.adapter
    seen = Int[]
    on(n -> push!(seen, n), ctrl.param_version)
    while a.ts[end] < 7
        CommonSolve.step!(ctrl)
    end
    i = findfirst(==(5.0), a.ts)
    @test a.ps[i - 1][1] == 1.5 && a.ps[i][1] == a.ps[end][1] == 0.5
    @test length(seen) == 1                                     # the widgets read the new value once
    da = only(filter(d -> d.name === :a, SI.inspectable_symbols(a)))
    @test SI.evaluate_symbol(a, da, i - 1) == 1.5 && SI.evaluate_symbol(a, da, i) == 0.5
    @test a.ps[i] === a.ps[end]                                 # unchanged parameters are not copied again
    close(v)
end

@testset "a run backwards in time" begin
    prob = TestModels.lv_prob(; tspan = (3.0, 0.0))
    v = live(prob)
    ctrl, a = v.controller, v.state.adapter
    @test ctrl.status[] === :paused
    CommonSolve.step!(ctrl, 3)
    @test SI.frame_count(a) == 4 && issorted(a.ts; rev = true)
    @test length(a.steps[end].ts) == SI.STEP_POINTS + 1         # drawn through the interpolant
    k = SI.current_frame(v.state)
    pt = SI.checkpoint!(ctrl)
    SI.set_parameter!(ctrl, :a, 1.2)
    CommonSolve.step!(ctrl, 2)
    SI.rewind!(ctrl)
    @test a.ts[end] == pt.t && SI.frame_count(a) == k
    SI.fork!(ctrl; edits = [:a => 1.1])
    b = SI.live_adapter(ctrl)
    while ctrl.status[] !== :finished
        CommonSolve.step!(ctrl, 5)
    end
    @test b.ts[1] == pt.t && abs(b.ts[end]) < 1.0e-12
    s = export_item(v.state; plot = false)
    m = run_script(s, prob)
    @test m.sol.u[end] ≈ b.us[end] rtol = 1.0e-8
    close(v)
end

@testset "the vector field belongs to the state that is shown" begin
    v = inspect(TestModels.lv_prob(), Tsit5(); plots = [PhaseSpec()])
    st, ctrl = v.state, v.controller
    CommonSolve.step!(ctrl, 8)
    before = SI.current_time(st)
    SI.set_parameter!(ctrl, :a, 2.2)
    CommonSolve.step!(ctrl, 8)
    # dx/dt = x (a - b y): the sign of the first rate changes at y = a / b
    crossing(f) = (r = f.f1[end, :]; k = findfirst(i -> r[i] > 0 >= r[i + 1], 1:(length(r) - 1)); f.gy[k])
    c = only(st.plots).canvas
    field() = c.vf_box[].data
    near(y) = isapprox(crossing(field()), y; atol = step_(field()))
    step_(f) = f.gy[2] - f.gy[1]
    @test near(2.2)
    SI.go_to_time!(st, before / 2)
    @test near(1.5) && c.plot.arg3[] === field()
    same = field()
    SI.go_to_time!(st, before / 3)                      # same parameters: nothing is sent
    @test field() === same
    SI.follow_live!(st)
    @test near(2.2)
    # a fork that has one state yet: the arrows cover what is visible
    SI.fork!(ctrl; edits = [:b => 0.5])
    @test field().valid && extrema(field().gx) == extrema(SI.field_box([SI.run_adapter(it) for it in st.items], c.projection)[1])
    close(v)

    # rates that depend on time
    prob = SI.SciMLBase.ODEProblem((du, u, p, t) -> (du[1] = u[2]; du[2] = -u[1] + sin(t); nothing), [1.0, 0.0], (0.0, 10.0))
    v = inspect(SI.SciMLBase.solve(prob, Tsit5()); plots = [PhaseSpec()])
    c = only(v.state.plots).canvas
    old = c.vf_box[].data.f2
    SI.go_to_time!(v.state, 1.5)
    @test c.vf_box[].data.f2 != old
    close(v)
end

@testset "Play, Step and a breakpoint bring the clock back" begin
    v = live()
    st, ctrl = v.state, v.controller
    CommonSolve.step!(ctrl, 6)
    SI.go_to_time!(st, 0.1)
    @test !SI.is_following(st)
    CommonSolve.step!(ctrl, 1)                          # from code: the clock stays where it was put
    @test !SI.is_following(st)
    SI.press_step!(ctrl)
    @test SI.is_following(st) && SI.current_time(st) == ctrl.state.adapter.ts[end]
    SI.go_to_time!(st, 0.1)
    SI.set_watch!(ctrl, "t > $(st.adapter.ts[end])")
    CommonSolve.step!(ctrl, 3)
    @test ctrl.status[] === :breakpoint && SI.is_following(st)
    close(v)
end

@testset "marks of edits have room above the curves" begin
    v = live(TestModels.lv_prob())
    ctrl = v.controller
    c = only(p.canvas for p in v.state.plots if p.canvas isa SI.TimeseriesCanvas)
    free() = (r = c.ax.finallimits[]; top = maximum(p[2] for l in [c.box[].data.lines; c.box[].data.active; c.box[].data.others] for p in l if !isnan(p[2])); (r.origin[2] + r.widths[2] - top) / r.widths[2] * c.ax.scene.viewport[].widths[2])
    CommonSolve.step!(ctrl, 8)
    @test free() < 12
    SI.fork!(ctrl; edits = [:a => 2.2])
    CommonSolve.step!(ctrl, 12)
    @test length(c.box[].data.edits) == 1
    @test free() >= SI.MARK_STRIP_PX - 1
    close(v)
end
