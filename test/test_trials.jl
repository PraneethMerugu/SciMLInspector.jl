# Editing a saved run in a session (src/trial.jl): the edited run next to its faint original, going back, keeping
# it, and what the plots, the legend, the saved arrangement and exports make of it.
using Test
using SciMLInspector
using SciMLBase: ODEProblem, SDEProblem, remake, solve
using OrdinaryDiffEqTsit5: Tsit5
const SI = SciMLInspector
using .TestModels

descriptor(st, name) = only(filter(d -> d.name === name, SI.resolve_symbols(SI.run_adapter(SI.find_item(st, SI.base_id(st))))))
function edit!(st, name, v; base = SI.base_id(st))
    tr = SI.set_trial_value!(st, base, descriptor(st, name), v)
    wait(tr.resolver)
    return tr
end
ids(st) = SI.item_id.(st.items)
lv() = solve(TestModels.lv_prob(), Tsit5())

@testset "an edit shows a new run in front of the original" begin
    sol = lv()
    v = inspect(sol; plots = [PhaseSpec(), TimeseriesSpec()], size = (600, 400))
    st = v.state
    versions = Int[]
    on_ = SI.Makie.Observables.on(x -> push!(versions, x), st.data_version)
    tr = edit!(st, :a, 2.0)
    @test tr.resolver.status[] === :done
    @test ids(st) == [:A, :A_edited] && st.active_item[] === :A_edited
    @test st.adapter.sol.u == solve(remake(sol.prob; p = [2.0, 1.0, 3.0, 1.0]), Tsit5()).u
    @test length(versions) == 1
    @test SI.is_ghost(st, :A) && !SI.is_ghost(st, :A_edited) && SI.is_trial(st, :A_edited) && !SI.is_trial(st, :A)
    @test SI.base_id(st) === :A && isempty(SI.compared_items(st))
    @test SI.item_label(st.items[2]) == "A edited" && SI.item_source_line(st.items[2]) == "A solved again · a 1.5 → 2.0"

    # plots: the edited run looks like a single run, the original is faint behind it
    phase, series = (ps.canvas for ps in st.plots)
    f = series.box[].data
    @test f.n == 2 && !SI._is_empty(f.lines[1]) && all(SI._is_empty, f.active)
    th = st.theme[]
    faint(hex) = SI.makie_color(SI.ghost_color(hex, th))
    @test Set(f.others_color[1]) == Set(faint.(th.series[1:2]))
    # readable, but less than the color itself
    @test all(c -> 3.0 <= SI.contrast_ratio(SI.ghost_color(c, th), th.plot_bg) < SI.contrast_ratio(c, th.plot_bg), th.series)
    @test length(unique(f.others_color[1])) == 2                                  # a faint color per variable
    @test SI._shown_encoding(st.plots[1], st.plots[1].encoding[]).id === :time
    @test all(==(faint(th.muted)), phase.box[].data.others_color)
    @test last.(SI.legend_items(series, st.plots[2]))[end] == SI.item_source_line(st.items[1])
    @test occursin("(faint)", SI.legend_items(series, st.plots[2])[end][2])

    # the next edit replaces the run; edits are relative to the original
    edit!(st, :y, 1.5)
    @test ids(st) == [:A, :A_edited] && st.adapter.sol.prob.p[1] == 2.0 && st.adapter.sol.u[1] == [1.0, 1.5]
    edit!(st, :a, 1.5)
    @test st.adapter.sol.prob.p == TestModels.LV_P && st.adapter.sol.u[1] == [1.0, 1.5]
    edit!(st, :y, 1.0)                                                             # as it was: no trial
    @test ids(st) == [:A] && st.active_item[] === :A && st.adapter.sol === sol && isempty(tr.edits)
    @test !SI.is_ghost(st, :A) && all(SI._is_empty, series.box[].data.others)
    close(v)
    @test !isopen(tr.resolver)
end

@testset "back to the original, and a run that is kept" begin
    v = inspect(lv(); plots = [PhaseSpec(), TimeseriesSpec()])
    st = v.state
    edit!(st, :a, 2.0)
    SI.select!(st, SI.StatePoint(:A_edited, 1.0))
    @test SI.workspace_spec(st).selection == SI.StatePoint(:A, 1.0)               # a trial is not saved
    @test SI.workspace_spec(st).active === nothing && isempty(SI.workspace_spec(st).items)
    SI.reset_trial!(st, :A)
    @test ids(st) == [:A] && st.selection[] == SI.StatePoint(:A, 1.0) && keys(st.appearances) == Set([:A])

    edit!(st, :a, 2.0)
    kept = SI.keep_trial!(st, :A)
    @test ids(st) == [:A, :B] && st.active_item[] === :B && SI.item_label(kept) == "B"
    @test st.appearances[:A].color != st.appearances[:B].color && !SI.is_ghost(st, :A)
    @test length(SI.compared_items(st)) == 1
    @test_throws ArgumentError SI.keep_trial!(st, :A)
    # B is edited from where it is, and names the run it came from
    edit!(st, :b, 1.2)
    @test ids(st) == [:A, :B, :B_edited] && st.adapter.sol.prob.p[1:2] == [2.0, 1.2]
    @test SI.is_ghost(st, :B) && !SI.is_ghost(st, :A)
    @test SI.item_source_line(st.items[3]) == "A solved again · a 1.5 → 2.0 · b 1.0 → 1.2"
    f = st.plots[2].canvas.box[].data
    @test !SI._is_empty(f.active[1]) && length(unique(f.others_color[1])) == 2     # A in its color, B faint
    # the original of the active trial made active itself: the trial is the faint one
    SI.activate_run!(st, :B)
    @test SI.is_ghost(st, :B_edited) && !SI.is_ghost(st, :B) && SI.base_id(st) === :B
    # another run is active while a result comes in: it stays so
    SI.activate_run!(st, :A)
    @test SI.base_id(st) === :A
    tr = st.trials[:B]
    SI.set_trial_value!(st, :B, only(filter(d -> d.name === :b, SI.resolve_symbols(tr.resolver.adapter))), 1.3)
    wait(tr.resolver)
    @test st.active_item[] === :A && SI.run_adapter(SI.find_item(st, :B_edited)).sol.prob.p[2] == 1.3
    SI.reset_trial!(st, :B)
    @test ids(st) == [:A, :B] && SI._next_item_id(st) === :C
    close(v)
end

@testset "the item list has one row for a run and its edited copy" begin
    a, b = lv(), solve(remake(TestModels.lv_prob(); p = [1.1, 1.0, 3.0, 1.0]), Tsit5())
    v = inspect(a, b)
    st = v.state
    edit!(st, :a, 2.0)
    @test length(SI._item_rows(st, st.theme[], Set{Int}(), "")) == 2
    act(s) = SI.item_action!(st, nothing, SI.Makie.Observable(Set{Int}()), s)
    act("eye:A")                                               # the original of the active run
    @test !SI.is_visible(st, :A) && st.active_item[] === :A_edited
    act("eye:A")
    act("steer:B")
    @test SI.item_id.(SI.compared_items(st)) == [:A, :A_edited]
    act("eye:A")                                               # now the run altogether
    @test isempty(SI.overlay_items(st))
    act("eye:A")
    act("steer:A_edited")
    @test SI.is_visible(st, :A) && st.active_item[] === :A_edited
    act("rename:A:low")
    @test SI.item_label(st.items[end]) == "low edited"
    @test_throws ArgumentError SI.remove_item!(st, :A)          # it is what the active run is an edit of
    act("steer:B")
    act("remove:A")
    @test ids(st) == [:B] && isempty(st.trials) && SI._next_item_id(st) === :C
    close(v)
end

@testset "values that cannot be used, and solves that fail" begin
    v = inspect(lv())
    st = v.state
    tr = edit!(st, :a, 2.0)
    good = st.adapter
    @test_throws ArgumentError SI.set_trial_value!(st, :A, descriptor(st, :a), NaN)
    @test tr.edits == Dict(:a => 2.0)
    close(v)

    # blows up for p > 0
    prob = ODEProblem((u, p, t) -> p[1] * u^2, 1.0, (0.0, 2.0), [-1.0])
    v = inspect(solve(prob, Tsit5()); plots = [TimeseriesSpec()])
    st = v.state
    p1 = only(filter(d -> d.kind === :parameter, SI.resolve_symbols(st.adapter)))
    set(x) = (tr = SI.set_trial_value!(st, :A, p1, x); wait(tr.resolver); tr)
    tr = set(-0.5)
    good = st.adapter
    set(1.0)
    @test tr.resolver.status[] === :failed && st.adapter === good                  # the last good run stays
    lvl, detail = SI._solve_detail(st, tr, :failed)
    @test lvl == "error" && occursin("still show the edited run · p[1] -1.0 → -0.5", detail)
    set(-0.25)
    @test tr.resolver.status[] === :done && st.adapter !== good
    close(v)
end

@testset "a run whose options cannot be guessed has its sliders switched off" begin
    sol = solve(TestModels.lv_prob(), Tsit5(); reltol = 1.0e-9, abstol = 1.0e-9)
    v = inspect(sol)
    st = v.state
    @test SI._has_sliders(st)                                                      # not known before the check
    tr = edit!(st, :a, 2.0)
    @test tr.resolver.status[] === :unavailable && ids(st) == [:A] && !SI._has_sliders(st)
    @test isempty(tr.edits) && SI._is_unusable(tr.resolver)                        # they show the values of the run
    @test occursin("solve_kwargs = (;)", last(SI._solve_detail(st, tr, :unavailable))) && first(SI._solve_detail(st, tr, :unavailable)) == "warn"
    close(v)
    v = inspect(sol; solve_kwargs = (; reltol = 1.0e-9, abstol = 1.0e-9))
    edit!(v.state, :a, 2.0)
    @test ids(v.state) == [:A, :A_edited]
    close(v)
end

@testset "exports of an edited run" begin
    v = inspect(lv(); plots = [TimeseriesSpec()])
    st = v.state
    edit!(st, :a, 2.0)
    code = SI.export_item(st)
    @test SI.script_lowers(code) && occursin("2.0", code) && occursin("Assumed options", code)
    whole = SI.export_workspace(st)
    @test SI.script_lowers(whole) && occursin("sol_A, sol_A_edited", whole)
    @test occursin("active = :B", whole) && occursin("A edited", whole)            # `inspect` calls them A and B
    close(v)
end

@testset "the clock covers the runs it is shown with" begin
    v = inspect(lv(); plots = [TimeseriesSpec()])
    st = v.state
    SI.go_to_time!(st, 5.0)
    edit!(st, :a, 2.0)
    @test abs(SI.current_time(st) - 5.0) < 0.5
    @test SI._timeline(st) == (0.0, 10.0)
    SI.reset_trial!(st, :A)
    @test abs(SI.current_time(st) - 5.0) < 0.5
    close(v)
end

@testset "a kept run is still there in a new page, but not for new data" begin
    v = inspect(lv(); plots = [TimeseriesSpec()])
    edit!(v.state, :a, 2.0)
    SI.keep_trial!(v.state, :A)
    edit!(v.state, :b, 1.2)
    SI.keep_trial!(v.state, :B)
    SI.activate_run!(v.state, :A)
    SI.remove_item!(v.state, :B)
    SI.rename_item!(v.state, :C, "slow prey")
    SI.activate_run!(v.state, :C)
    p = v.build()
    st = p.state
    @test ids(st) == [:A, :C] && st.active_item[] === :C && SI.item_label(st.items[2]) == "slow prey"
    @test st.adapter.sol === v.state.adapter.sol && st.adapter !== v.state.adapter
    @test SI._next_item_id(st) === :D
    edit!(st, :a, 2.2)                                          # and can be edited again
    @test st.adapter.sol.prob.p[1:2] == [2.2, 1.2] && ids(v.state) == [:A, :C]
    SI.close_state!(st)
    close(v)

    # the cell of a notebook runs again with other data
    cleanups = Any[]
    ctx = (; notebook = "nb-trials", docid = "d1", cell = () -> "c1", cleanup = f -> push!(cleanups, f))
    cell(f) = task_local_storage(f, :slate_ctx, ctx)
    v = cell(() -> inspect(lv()))
    edit!(v.state, :a, 2.0)
    SI.keep_trial!(v.state, :A)
    foreach(f -> f(), cleanups)
    v = cell(() -> inspect(lv()))
    @test ids(v.state) == [:A] && v.state.active_item[] === :A
    close(v)
end

@testset "a kept run that goes back to the values of the first one" begin
    sol = lv()
    v = inspect(sol; plots = [TimeseriesSpec()])
    st = v.state
    edit!(st, :a, 2.0)
    SI.keep_trial!(st, :A)
    for before in (1.6, nothing)                       # by a step in between, and at once
        before === nothing || edit!(st, :a, before)
        tr = edit!(st, :a, 1.5)
        @test tr.resolver.status[] === :done && st.active_item[] === :B_edited
        @test st.adapter.sol.prob.p[1] == 1.5 && st.adapter.sol.u == sol.u
        @test SI.trial_changes(st, :B) == ["a 2.0 → 1.5"]
        @test !occursin("NaN", SI._solve_line(tr, :done))
        it = SI.find_item(st, :B_edited)
        @test SI.item_source_line(it) == "same as A" && SI.item_faithfulness(it).level === SI.Exact
        SI.reset_trial!(st, :B)
    end
    # and it can be kept
    edit!(st, :a, 1.5)
    @test SI.item_id(SI.keep_trial!(st, :B)) === :C && SI.script_lowers(SI.export_item(st))
    close(v)
end

@testset "what the page says about an edit" begin
    v = inspect(lv(); plots = [TimeseriesSpec(), StepSizeSpec()])
    st = v.state
    edit!(st, :a, 2.2)
    SI.keep_trial!(st, :A)
    # relative to the run it was made from, not to the first one
    tr = edit!(st, :a, 1.7)
    @test SI.trial_changes(st, :B) == ["a 2.2 → 1.7"]
    edit!(st, :x, 1.1)
    @test SI.trial_changes(st, :B) == ["a 2.2 → 1.7", "x(0.0) 1.0 → 1.1"]
    steps = SI.legend_items(st.plots[2].canvas, st.plots[2])
    @test steps[1][2] == "B edited" && "B, original (faint)" in getindex.(steps, 2)
    # stopping keeps the wanted values in the sliders, so the text says what is drawn
    @test last(SI._solve_detail(st, tr, :cancelled)) == "The plots still show the edited run · a 2.2 → 1.7 · x(0.0) 1.0 → 1.1."
    # a slow run is solved when the slider is let go
    SI.set_trial_value!(st, :B, descriptor(st, :a), 1.9; solve = false)
    @test SI._solve_line(tr, :done) == "Let go to solve"
    edit!(st, :a, 1.9)
    @test startswith(SI._solve_line(tr, :done), "Solved in")
    @test_throws ArgumentError SI.set_trial_value!(st, :B, descriptor(st, :a), Inf)
    @test startswith(SI._solve_line(tr, :done), "Solved in")
    SI.reset_trial!(st, :B)
    # an original that was hidden as another run is shown again with its edit
    SI.set_item_visible!(st, :A, false)
    SI.activate_run!(st, :A)
    edit!(st, :a, 1.8)
    @test SI.is_visible(st, :A) && any(it -> SI.item_id(it) === :A, SI.overlay_items(st))
    close(v)
end
