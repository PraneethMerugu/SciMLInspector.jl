# Core value types (src/core): cursors, availability, faithfulness, provenance, items,
# selections and quantities, and their methods on the built-in adapters.
using Test
using SciMLInspector
using SciMLBase: SciMLBase, DiscreteProblem, ODEProblem, init, solve
using CommonSolve: CommonSolve
using OrdinaryDiffEqTsit5: Tsit5
const SI = SciMLInspector
using .TestModels

core_desc(a, nm) = only(filter(d -> d.name === nm, SI.inspectable_symbols(a)))

# a run with chosen frames, to test the mapping itself
struct GridAdapter{T} <: SI.AbstractRunAdapter
    ts::Vector{T}
    kind::Symbol
end
SI.frame_count(a::GridAdapter) = length(a.ts)
SI.run_times(a::GridAdapter) = a.ts
SI.interpolation_kind(a::GridAdapter) = a.kind
SI.inspectable_symbols(::GridAdapter) = SI.SymbolDescriptor[]

@testset "cursor to frame" begin
    at(a, t) = SI.frame_at(a, SI.TimeCursor(t))
    lin = GridAdapter([0.0, 1.0, 3.0], :linear)
    @test at.(Ref(lin), [0.0, 0.4, 0.6, 1.9, 2.1, 3.0]) == [1, 1, 2, 2, 3, 3]
    @test at(lin, -0.1) === nothing && at(lin, 3.1) === nothing      # outside the run: no frame
    prev = GridAdapter([0.0, 1.0, 3.0], :previous)
    @test at.(Ref(prev), [0.0, 0.99, 1.0, 2.9, 3.0]) == [1, 1, 2, 2, 3]
    # recorded before and after an event: the later record wins
    @test at(GridAdapter([0.0, 1.0, 1.0, 2.0], :linear), 1.0) == 3
    # integrated backwards
    back = GridAdapter([3.0, 1.0, 0.0], :linear)
    @test at.(Ref(back), [3.0, 1.9, 0.4, 0.0]) == [1, 2, 3, 3]
    @test at(back, 3.5) === nothing
    steps = GridAdapter([0, 10, 20], :linear)
    @test SI.time_domain(steps).clock === :step
    @test SI.frame_at(steps, SI.StepCursor(19)) == 2
    @test SI.frame_at(steps, SI.TimeCursor(10.0)) === nothing        # the other clock
    @test SI.frame_at(lin, SI.StepCursor(1)) === nothing
    @test SI.frame_at(lin, SI.NoCursor()) === nothing
    @test_throws ArgumentError SI.TimeCursor(NaN)
    @test_throws ArgumentError SI.TimeDomain(:mcs, 0, 1, "")
end

@testset "clock and frames of the built-in adapters" begin
    sol = TestModels.lv_sol()
    a = SolutionAdapter(sol)
    @test SI.time_domain(a) == SI.TimeDomain(:time, 0.0, 10.0, "t")
    @test 5.0 in SI.time_domain(a) && !(11.0 in SI.time_domain(a))
    @test SI.interpolation_kind(a) === :dense
    @test all(i -> SI.frame_at(a, SI.TimeCursor(sol.t[i])) == i, eachindex(sol.t))
    @test SI.interpolation_kind(SolutionAdapter(TestModels.heat1_sol())) === :linear    # saveat
    @test SI.interpolation_kind(SolutionAdapter(TestModels.sde_sol())) === :linear
    @test SI._piecewise_constant(nothing, DiscreteProblem((u, p, t) -> u, 1.0, (0, 3)))

    live = IntegratorAdapter(init(TestModels.lv_prob(), Tsit5()))
    for _ in 1:4
        CommonSolve.step!(live.integ)
        SI.record!(live)
    end
    ts = SI.run_times(live)
    @test SI.interpolation_kind(live) === :linear
    @test SI.time_domain(live).t1 == ts[end]
    @test SI.frame_at(live, SI.TimeCursor(ts[2])) == 2
    @test SI.frame_at(live, SI.TimeCursor(ts[2]; follow_live = true)) == 5
    @test SI.frame_at(live, SI.TimeCursor(9.9)) === nothing                             # not reached yet

    ens = inspect(TestModels.lv_sweep_ens()).state.adapter
    @test SI.time_domain(ens) == SI.TimeDomain(:time, 0.0, 10.0, "t")
    @test SI.interpolation_kind(ens) === :linear
    @test SI.frame_at(ens, SI.TimeCursor(0.52)) == 6

    s = SummaryRunAdapter((; a = 1.0))
    @test SI.time_domain(s).clock === :none && SI.interpolation_kind(s) === :none
    @test SI.frame_at(s, SI.NoCursor()) == 1 && SI.frame_at(s, SI.TimeCursor(3.0)) == 1
    sens = inspect(TestModels.lv_summary_ensprob(), TestModels.lv_summary_ens()).state.adapter
    @test SI.time_domain(sens).clock === :none && SI.interpolation_kind(sens) === :none
end

@testset "availability" begin
    @test SI.available().ok
    @test !SI.unavailable("no history").ok && SI.unavailable("no history").reason == "no history"
    @test_throws ArgumentError SI.unavailable("")
end

@testset "faithfulness: worst wins, caveats accumulate" begin
    exact = SI.Faithfulness(SI.Exact; caveats = ["defaults"])
    sde = SI.Faithfulness(SI.SameDistribution; caveats = ["noise"])
    f3, f5 = SI.Faithfulness(SI.FromTime; from_t = 3), SI.Faithfulness(SI.FromTime; from_t = 5)
    @test SI.combine(exact, sde).level === SI.SameDistribution
    @test SI.combine(exact, sde, exact).caveats == ["defaults", "noise"]
    @test SI.combine(f3, sde).from_t == 3.0
    @test SI.combine(f3, f5).from_t == SI.combine(f5, f3).from_t == 5.0
    none = SI.Faithfulness(SI.NotReproducible)
    unv = SI.Faithfulness(SI.Unverified)
    @test SI.combine(exact, unv).level === SI.Unverified && SI.combine(unv, sde).level === SI.SameDistribution
    @test SI.combine(none, f3) == SI.Faithfulness(SI.NotReproducible)
    @test SI.faith_label.((exact, unv, sde, f3, none)) == ("Exact", "Unverified", "Same distribution", "From t = 3.0", "Not reproducible")
    @test_throws ArgumentError SI.Faithfulness(SI.FromTime)
    @test_throws ArgumentError SI.Faithfulness(SI.Exact; from_t = 1)
end

struct PluginEvent <: SI.AbstractProvenanceEvent
    t::Float64
end

@testset "provenance: event log, labels, frozen parents" begin
    a = SolutionAdapter(TestModels.lv_sol())
    da, db = core_desc(a, :a), core_desc(a, :b)
    p = SI.Provenance(SI.NotebookSource())
    SI.log_event!(p, SI.ParameterEdit(1.0, da, 1.5, 1.6))
    SI.log_event!(p, SI.ParameterEdit(1.0, db, 1.0, 2.0))
    SI.log_event!(p, SI.ParameterEdit(1.0, da, 1.6, 1.8))          # same slider drag
    @test length(p.events) == 2
    @test SI.event_label(p.events[end]) == "a 1.5 → 1.8"
    SI.log_event!(p, SI.ParameterEdit(1.0, da, 1.8, 1.5))          # back to where it was
    @test [e.desc.name for e in p.events] == [:b]
    SI.log_event!(p, SI.ParameterEdit(2.0, db, 2.0, 3.0))          # another time: another edit
    @test length(p.events) == 2
    @test SI.provenance_faithfulness(p).level === SI.Exact
    SI.log_event!(p, SI.HistoryTrimmed(0.1))
    SI.log_event!(p, SI.HistoryTrimmed(0.4))
    @test count(e -> e isa SI.HistoryTrimmed, p.events) == 1

    frozen = copy(p)
    child = SI.Provenance(SI.ForkSource(:A, 2.0, frozen, [SI.ParameterEdit(2.0, da, 1.5, 0.5)]; note = "history from A"))
    @test SI.source_label(child.source) == "forked from A at t = 2.0 · a 1.5 → 0.5 · history from A"
    SI.log_event!(p, PluginEvent(3.0))
    @test length(frozen.events) == 3                                # the fork's record did not move
    @test SI.provenance_faithfulness(child).level === SI.Exact
    fp = SI.provenance_faithfulness(p)                              # no exporter for a plugin event
    @test fp.level === SI.FromTime && fp.from_t == 3.0
    @test SI.provenance_faithfulness(SI.Provenance(SI.ForkSource(:A, 4.0, p, []))).level === SI.FromTime
    @test SI.event_faithfulness(SI.Reinitialized(1.0, "rewind"; exact = false)).level === SI.SameDistribution
    @test SI.event_label(SI.Reinitialized(1.0, "re-solved", 0.179)) == "re-solved (max Δ 0.179)"
    @test_throws ArgumentError SI.StateEdit(0.0, [1, 2], [0.0], [1.0], "x")
end

@testset "items, groups and appearance" begin
    a = SolutionAdapter(TestModels.lv_sol())
    it = SI.SolutionItem(:A, a)
    @test (SI.item_id(it), SI.item_label(it)) == (:A, "A") && SI.run_adapter(it) === a
    @test !SI.is_steerable(it) && SI.source_label(SI.provenance(it).source) == "from code"
    @test SI.item_faithfulness(it).level === SI.Unverified && !isempty(SI.item_faithfulness(it).caveats)
    @test SI.item_faithfulness(SI.SolutionItem(:A, SolutionAdapter(TestModels.sde_sol()))).level === SI.Unverified   # seed recorded
    @test SI.item_faithfulness(SI.SolutionItem(:A, SummaryRunAdapter((; a = 1.0)))).level === SI.NotReproducible

    ea = inspect(TestModels.sde_rep_ens()).state.adapter
    g = SI.EnsembleItemGroup(:ens, ea)
    @test SI.child_count(g) == 3
    c2 = SI.child(g, 2)
    @test SI.child_count(c2) == 4 && SI.item_id(c2) === Symbol("ens-c2")
    m = SI.child(c2, 3)
    @test SI.item_id(m) === Symbol("ens-7") && SI.run_adapter(m) === ea.members[7]
    @test SI.provenance(m).source == SI.MemberSource(:ens, 7)
    @test SI.item_id(SI.PinnedItem(m)) === Symbol("pin-7") && SI.run_adapter(SI.PinnedItem(m)) === ea.members[7]
    @test_throws BoundsError SI.child(g, 4)
    x = core_desc(ea, :x)
    agg = SI.group_aggregate(c2, x)
    vals = [ea.members[i].sol[:x][end] for i in 5:8]
    @test agg.mean[end] ≈ sum(vals) / 4
    @test agg.std[end] ≈ sqrt(sum(abs2, vals .- sum(vals) / 4) / 3)
    @test length(agg.t) == length(agg.mean)

    dark, light = SI.InspectorTheme(:dark), SI.InspectorTheme(:light)
    ap = SI.ItemAppearance(; color = 2)
    @test SI.item_color(ap, dark) == dark.series[2] && SI.item_color(ap, light) == light.series[2]
    @test SI.item_color(SI.ItemAppearance(; color = "#ff0000"), dark) == "#ff0000"
    @test_throws ArgumentError SI.ItemAppearance(; color = "red")
end

@testset "quantities" begin
    a = SolutionAdapter(TestModels.lv_sol())
    q = SI.quantity(a, :x)
    @test SI.quantity_label(q) == "x" && SI.quantity_value(q, a, 3) == a.sol[:x][3]
    e = SI.quantity(a, "x * y")
    @test SI.quantity_label(e) == "x * y" && SI.quantity_value(e, a, 3) ≈ a.sol[:x][3] * a.sol[:y][3]
    @test SI.quantity(a, q) === q
    @test_throws ArgumentError SI.quantity(a, :nope)
    @test_throws SI.SafeExprError SI.quantity(a, "nope + 1")
end

@testset "selections" begin
    a = SolutionAdapter(TestModels.lv_sol())
    c = SI.TimeCursor(2.0)
    s = SI.StatePoint(:A, a.sol.t[4])
    @test SI.selection_item(s) === :A && SI.selection_time(s) == a.sol.t[4]
    @test SI.resolve(s, a, c).status === :present
    @test occursin("x = $(SI._fmt(a.sol[:x][4]))", SI.selection_summary(s, a, c))
    @test SI.resolve(SI.StatePoint(:A, 99.0), a, c).status === :absent
    @test SI.selection_item(SI.NoSelection()) === nothing && SI.resolve(SI.NoSelection(), a, c).status === :absent

    f = SolutionAdapter(TestModels.heat2_sol())
    site = SI.SiteSelection(:A, (3, 4))
    fc = SI.TimeCursor(f.sol.t[6])
    @test SI.selection_time(site) === nothing                        # follows the cursor
    @test occursin("u = $(SI._fmt(f.sol.u[6][3, 4]))", SI.selection_summary(site, f, fc))
    ser = SI.selection_series(site, f)
    @test ser.t == f.sol.t && ser.y == [u[3, 4] for u in f.sol.u]
    @test SI.resolve(SI.SiteSelection(:A, (99, 1)), f, fc).status === :absent
    @test SI.selection_series(SI.SiteSelection(:A, (99, 1)), f) === nothing
    @test SI.selection_series(s, a) === nothing

    ea = inspect(TestModels.sde_rep_ens()).state.adapter
    @test SI.resolve(SI.MemberSelection(:ens, 13), ea, c).status === :absent
    @test startswith(SI.selection_summary(SI.MemberSelection(:ens, 7), ea, c), "member #7")
    @test endswith(SI.selection_summary(SI.ConditionSelection(:ens, 2), ea, c), "4 member(s)")
    m = SummaryRunAdapter((; alpha = 1.5))
    @test SI.selection_summary(SI.MetricSelection(:A, :alpha), m, SI.NoCursor()) == "alpha = 1.5"
    @test_throws ArgumentError SI.Resolution(:gone, s)
end

@testset "comparing parameter objects" begin
    same(a, b) = SI._same_p(a, b)
    @test same([1.0, NaN], [1.0, NaN]) && !same([1.0], [2.0]) && !same([1.0], [1.0, 2.0])
    @test same((; a = 1.0, k = [1.0, 2.0]), (; a = 1.0, k = [1.0, 2.0])) && !same((; a = 1.0, k = [1.0]), (; a = 1.0, k = [3.0]))
    @test same(Ref(1.0), Ref(1.0)) && !same(Ref(1.0), Ref(2.0))
    @test same((sin, "x", [[1, 2], [3]]), (sin, "x", [[1, 2], [3]])) && !same(([[1, 2]],), ([[1, 5]],))
    @test same(nothing, nothing) && !same(nothing, 1.0) && same(SciMLBase.NullParameters(), SciMLBase.NullParameters())
    p = (; k = [1.0])                       # an array inside a NamedTuple can change in place
    s = SI._snapshot_p(p)
    p.k[1] = 2.0
    @test s.k == [1.0] && !same(p, s)
end

@testset "whether a problem is random" begin
    decay(u, p, t) = -u
    @test SI.is_random(SciMLBase.ODEProblem(decay, 1.0, (0.0, 1.0))) === false
    @test SI.is_random(SciMLBase.SDEProblem(decay, decay, 1.0, (0.0, 1.0))) === true
    @test SI.is_random(nothing) === false
    @test ismissing(SI.is_random("a problem of another package"))      # its runs are not called exact
end

@testset "questions without an answer" begin
    @test SI.attempt(() -> 1, 2, "a number") == 1
    @test (@test_logs min_level = Base.CoreLogging.Debug (:debug, r"goes on without a number") SI.attempt(() -> error("no"), 2, "a number")) == 2
    @test_throws InterruptException SI.attempt(() -> throw(InterruptException()), 2, "a number")
end
