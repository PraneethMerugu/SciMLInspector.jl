# Test groups (env SCIML_INSPECTOR_TEST_GROUP): "unit", "qa", "browser", "support", or "all" (default: unit and qa).
# "support" checks every kind of run against plain solves (test_support.jl). It takes much longer than the rest, so "all" leaves it
# out. Run it in parts, in several processes: SCIML_INSPECTOR_SUPPORT="stiff|delay" takes groups or names of cases.
# "all" runs the browser suite only when SCIML_INSPECTOR_BROWSER=1, because it needs Node.js
# (test/browser, `npm ci`) and a Chrome/Chromium binary (CHROME_PATH, default
# /usr/bin/google-chrome).

using Test

const GROUP = get(ENV, "SCIML_INSPECTOR_TEST_GROUP", "all")
const RUN_BROWSER = GROUP == "browser" || (GROUP == "all" && get(ENV, "SCIML_INSPECTOR_BROWSER", "0") == "1")

include("models.jl")

@testset "SciMLInspector" begin
    if GROUP in ("all", "unit")
        @testset "SafeExpr" include("test_safe_expr.jl")
        @testset "Adapters" include("test_adapters.jl")
        @testset "Core value types" include("test_core.jl")
        @testset "Fork rules" include("test_fork_rules.jl")
        @testset "Diagnostics" include("test_diagnostics.jl")
        @testset "Invariants (DESIGN §6)" include("test_invariants.jl")
        @testset "Shared clock, selections, click tools" include("test_cursor.jl")
        @testset "Plot specs, links, layouts" include("test_plots.jl")
        @testset "Makie recipes" include("test_recipes.jl")
        @testset "What is drawn is what was solved" include("test_drawing.jl")
        @testset "Workspaces: code, memory, several runs" include("test_workspace.jl")
        @testset "LiveController" include("test_live.jl")
        @testset "Live runs: events, callbacks, jumps" include("test_live_events.jl")
        @testset "Starting at an event" include("test_event_start.jl")
        @testset "Forks by problem type (DDE, DAE)" include("test_fork_problem_types.jl")
        @testset "Export" include("test_export.jl")
        @testset "Export of live items" include("test_export_live.jl")
        @testset "Solving a finished run again" include("test_resolve.jl")
        @testset "Solving again, by problem type" include("test_resolve_kinds.jl")
        @testset "Solving again, what is known about the options" include("test_resolve_options.jl")
        @testset "Solving again in the background" include("test_resolve_background.jl")
        @testset "Editing a saved run" include("test_trials.jl")
        @testset "Step sizes" include("test_steps.jl")
        @testset "Ensembles" include("test_ensemble.jl")
        @testset "ModelingToolkit extension" include("test_mtk.jl")
        @testset "Memoized ensembles" include("test_memo.jl")
        @testset "KaimonSlate extension, host binding, snapshots" include("test_slate.jl")
        @testset "Views in other pages, BonitoBook" include("test_hosts.jl")
        @testset "App" include("test_app.jl")
        @testset "A domain package (plugin_fixture)" include("test_plugin.jl")
        @testset "Precompile workload" include("test_precompile.jl")
    end
    if GROUP in ("all", "qa")
        @testset "QA" include("qa.jl")
    end
    if GROUP == "support"
        include("test_support.jl")
    end
    if RUN_BROWSER
        @testset "Browser (headless Chromium WebGL)" include("browser_tests.jl")
    end
end
