# Serves the browser-test fixture views on one Bonito server.
#   julia --project=<env with test deps> test/browser/serve_fixtures.jl <port> [ready_file [routes]]
# Writes `ready_file` (JSON with base URL and routes) once serving. Used by
# test/browser_tests.jl and for manual debugging.

using SciMLInspector
using SciMLInspector: Bonito
using SciMLInspector.Bonito: @js_str, DOM
using OrdinaryDiffEqTsit5: Tsit5
using SciMLBase: CheckInit, DDEProblem, ODEFunction, ODEProblem, remake
using DelayDiffEq: MethodOfSteps
using OrdinaryDiffEqNonlinearSolve: OrdinaryDiffEqNonlinearSolve   # solves algebraic states again after an edit
using OrdinaryDiffEqRosenbrock: Rodas5P
using Observables: Observable
using CommonSolve: solve
using SlateExtensionsBase: SlateExtensionsBase   # loads SciMLInspectorSlateExt (Slate palettes)

isdefined(Main, :TestModels) || include(joinpath(@__DIR__, "..", "models.jl"))
using .TestModels
isdefined(Main, :MTKModels) || include(joinpath(@__DIR__, "..", "mtk_models.jl"))
using .MTKModels: mtk_nested
isdefined(Main, :CellFixture) || include(joinpath(@__DIR__, "..", "plugin_fixture", "CellFixture.jl"))
using .CellFixture

# Live view bound to a simulated host notebook control `a` (KaimonSlate `@bind a hidden(...)`).
# `set_bind` stands in for the notebook: it echoes the value back into the control, except
# 0.77, which the "notebook" clamps to 1.11 (exercises host -> slider sync).
follow(o) = (n, f) -> (h = SciMLInspector.Observables.on(f, o); () -> SciMLInspector.Observables.off(h))
const BOUND_A = Observable{Any}(2.0)
const BOUND_WRITES = Tuple{Symbol, Float64}[]
function bound_view()
    ctx = (;
        notebook = "fixture", bind_names = () -> [:a], bind_value = n -> BOUND_A[], on_bind = follow(BOUND_A), cleanup = f -> nothing,
    )
    set_bind = (n, x) -> (push!(BOUND_WRITES, (n, x)); BOUND_A[] = x == 0.77 ? 1.11 : x; nothing)
    return task_local_storage(:slate_ctx, ctx) do
        inspect(TestModels.lv_prob(), Tsit5(); title = "Host-bound live view", set_bind)
    end
end

# Bound to a notebook slider `a` declared as 0.5:0.05:3.0: the inspector slider mirrors those
# stops, and values the control cannot take are never written back.
const DOMAIN_A = Observable{Any}(1.5)
const DOMAIN_WRITES = Tuple{Symbol, Any}[]
function bound_domain_view()
    w = SlateExtensionsBase.Widget("slider", (; min = 0.5, max = 3.0, step = 0.05), 1.5)
    ctx = (;
        notebook = "fixture", bind_names = () -> [:a], bind_value = n -> DOMAIN_A[], on_bind = follow(DOMAIN_A),
        bind_widget = n -> n === :a ? w : nothing, cleanup = f -> nothing,
    )
    set_bind = (n, x) -> (push!(DOMAIN_WRITES, (n, x)); DOMAIN_A[] = x; nothing)
    return task_local_storage(:slate_ctx, ctx) do
        inspect(TestModels.lv_prob(), Tsit5(); title = "Domain-bound live view", set_bind)
    end
end

# A notebook page with one cell. "Run" evaluates the cell again with the next `a` and replaces its output in
# every open page, as KaimonSlate does; the scripts in the output run each time.
const CELL_CLEANUPS = Any[]
const CELL_HTML = Observable("")
const CELL_RUNS = Observable(0)
function run_cell!()
    fs = copy(CELL_CLEANUPS); empty!(CELL_CLEANUPS); foreach(f -> f(), fs)
    a = (1.5, 1.0, 2.5, 1.5)[mod1(CELL_RUNS[] + 1, 4)]
    ctx = (; notebook = "fixture", docid = "fixture", cell = () -> "view", cleanup = f -> push!(CELL_CLEANUPS, f))
    v = task_local_storage(() -> inspect(solve(remake(TestModels.lv_prob(); p = [a, 1.0, 3.0, 1.0]), Tsit5()); title = "In a cell"), :slate_ctx, ctx)
    CELL_HTML[] = sprint(show, MIME"text/html"(), v)
    CELL_RUNS[] += 1
    return v
end
# the same page with a live view below a tall first cell
function live_cell_html()
    ctx = (; notebook = "fixture", docid = "fixture", cell = () -> "live", cleanup = f -> nothing)
    prob = remake(TestModels.lv_prob(); tspan = (0.0, 1.0e5))
    v = task_local_storage(() -> inspect(prob, Tsit5(); title = "Live in a cell", max_history = 2000), :slate_ctx, ctx)
    return Observable(sprint(show, MIME"text/html"(), v))
end
function notebook_page(html_source = CELL_HTML; above = 0)
    return Bonito.App(; title = "Notebook", favicon = Bonito.Asset(SciMLInspector._FAVICON_PATH)) do session
        run = Bonito.Button("Run")
        SciMLInspector.on(_ -> run_cell!(), session, run.value)
        out = DOM.div(; class = "output")
        html = map(identity, session, html_source)
        Bonito.onjs(session, html, js"""h => show(h)""")
        Bonito.evaljs(session, js"""(() => { window.show = h => { const o = $(out); o.innerHTML = h;
            o.querySelectorAll('script').forEach(s => { const n = document.createElement('script'); n.textContent = s.textContent; s.replaceWith(n); }); };
            window.show($(html).value); })()""")
        return DOM.div(DOM.div(run; id = "run"), DOM.div(map(string, session, CELL_RUNS); id = "runs"), DOM.div(; id = "above", style = "height:$(above)px"), DOM.div(out; id = "cell-view"); style = "max-width:1100px")
    end
end

# A page of someone else with text, a slider and two live views, the second in an output that is replaced like
# that of a notebook cell.
const EMBED_RUNS = Any[]
function embed_page()
    return Bonito.App(; title = "Embedding page", favicon = Bonito.Asset(SciMLInspector._FAVICON_PATH)) do session
        # long enough to be still running when it is replaced
        long(; kw...) = inspect(remake(TestModels.lv_prob(); tspan = (0.0, 1.0e5)), Tsit5(); max_history = 2000, kw...)
        sl = Bonito.Slider(0.5:0.25:3.0; value = 1.5)
        output = Observable{Any}(long(; title = "Second view"))
        empty!(EMBED_RUNS); push!(EMBED_RUNS, output[])
        again = Bonito.Button("Run again")
        SciMLInspector.on(_ -> (push!(EMBED_RUNS, long(; title = "Second view, again")); output[] = EMBED_RUNS[end]), session, again.value)
        states = Bonito.Button("States")
        shown = Observable("")
        SciMLInspector.on(_ -> (shown[] = join([(isopen(v) ? "open" : "closed") * (istaskdone(v.controller.task) ? " ended" : "") for v in EMBED_RUNS], ", ")), session, states.value)
        return DOM.div(
            DOM.p("Text before the views."), DOM.div(sl, DOM.span(sl.value; id = "slider-value"); id = "slider"),
            DOM.div(long(; title = "First view", bind = (; a = sl)); id = "one"),
            DOM.div(again; id = "again"), DOM.div(states; id = "states"), DOM.div(shown; id = "shown"),
            DOM.div(output; id = "two"); style = "max-width:1000px",
        )
    end
end

# What a BonitoBook page looks like to a view: an entry in the session, and colors that follow the browser or an
# attribute of the page.
function book_page()
    css = """html{background:#fff;color:#222}@media (prefers-color-scheme: dark){html{background:#1e1e1e;color:#ddd}}
    :root[data-bonitobook-theme='light']{background:#fff}:root[data-bonitobook-theme='dark']{background:#1e1e1e}"""
    return Bonito.App(; title = "Book", favicon = Bonito.Asset(SciMLInspector._FAVICON_PATH)) do session
        Bonito.set_metadata!(session, :current_book, (; theme_preference = Observable("dark")))
        DOM.div(DOM.style(css), DOM.div(inspect(TestModels.lv_sol()); id = "one"), DOM.div(inspect(TestModels.lv_sol(); theme = :dark); id = "two"))
    end
end

# Delayed logistic, and a mass-matrix DAE (0 = z - k x^2) whose integrator only checks the
# constraint or re-solves it.
delay_hist(p, t; idxs = nothing) = idxs === nothing ? [0.5] : 0.5
delay!(du, u, h, p, t) = (du[1] = p[1] * u[1] * (1 - h(p, t - p[2]; idxs = 1)); nothing)
delay_prob() = DDEProblem(delay!, [0.5], delay_hist, (0.0, 12.0), [1.8, 1.0]; constant_lags = [1.0])
constraint!(du, u, p, t) = (du[1] = -u[1] + u[2]; du[2] = u[2] - p[1] * u[1]^2; nothing)
dae_prob() = ODEProblem(ODEFunction(constraint!; mass_matrix = [1.0 0.0; 0.0 0.0]), [0.6, 0.36], (0.0, 6.0), [1.0])

# more members than time plots draw one by one
replicated_sweep() = [solve(remake(TestModels.lv_prob(); p = [a, 1.0, 3.0, 1.0]), Tsit5(); saveat = 0.1) for a in range(1.0, 2.5; length = 16) for _ in 1:4]

# Solving it takes about a second, however fast the computer is.
function slow_run()
    f(u, p, t) = (sleep(0.003); -p[1] * u)
    return solve(ODEProblem(f, [1.0], (0.0, 5.0), [1.0]), Tsit5(); adaptive = false, dt = 0.1)
end

two_runs() = (p = TestModels.lv_prob(); (solve(p, Tsit5()), solve(remake(p; p = [1.1, 1.0, 3.0, 1.0], tspan = (0.0, 7.0)), Tsit5())))

# Views by route, each made when it is asked for.
function fixture_views()
    return Dict(
        "/phase" => () -> inspect(TestModels.lv_sol(); title = "Lotka–Volterra (solution)", invariants = ["x + y"]),
        "/plots" => () -> inspect(TestModels.lv_sol(); title = "Several plots"),
        "/runs" => () -> inspect(two_runs()...; title = "Two saved runs", items = [ItemSpec(:B; label = "low a")]),
        "/solve-slow" => () -> inspect(slow_run(); title = "A run that takes a second", solve_kwargs = (;)),
        "/solve-unknown" => () -> inspect(solve(TestModels.lv_prob(), Tsit5(); reltol = 1.0e-9, abstol = 1.0e-9); title = "Options that cannot be guessed"),
        "/lorenz" => () -> inspect(TestModels.lorenz_sol(); title = "Lorenz attractor"),
        "/field" => () -> inspect(TestModels.heat2_sol(); title = "Heat equation 2-D field", theme = :light),
        "/kymo" => () -> inspect(TestModels.heat1_sol(); title = "Heat equation 1-D kymograph"),
        "/live" => () -> inspect(TestModels.lv_prob(), Tsit5(); title = "Live Lotka–Volterra"),
        "/live-dde" => () -> inspect(delay_prob(), MethodOfSteps(Tsit5()); title = "Live delayed logistic (DDE)"),
        "/live-dae" => () -> inspect(dae_prob(), Rodas5P(); title = "Live DAE, constraint only checked", init_kwargs = (; initializealg = CheckInit())),
        "/live-dae-fix" => () -> inspect(dae_prob(), Rodas5P(); title = "Live DAE, constraint re-solved"),
        "/summary" => () -> inspect((; alpha = 1.0, beta = -2.5, residual = 1.0e-9); title = "Summary metrics"),
        "/ensemble" => () -> inspect(TestModels.lv_sweep_ens(); title = "LV sweep (a × d)"),
        "/ens-sde" => () -> inspect(TestModels.sde_rep_ens(); title = "SDE replicates", theme = :light),
        "/ens-large" => () -> inspect(replicated_sweep(); title = "16 conditions, 4 members each"),
        "/ens-field" => () -> inspect(TestModels.heat2_ens(); title = "Heat 2-D diffusion sweep"),
        "/ens-kymo" => () -> inspect(TestModels.heat1_ens(); title = "Heat 1-D diffusion sweep"),
        "/mtk" => () -> inspect(ODEProblem(mtk_nested(), [], (0.0, 20.0)), Tsit5(); title = "ModelingToolkit subsystems (live)"),
        "/bound" => () -> bound_view(),
        "/bound-domain" => () -> bound_domain_view(),
        "/nord" => () -> inspect(TestModels.lv_sol(); title = "Slate nord palette", theme = :nord),
        "/ens-summary" => () -> inspect(TestModels.lv_summary_ensprob(), TestModels.lv_summary_ens(); title = "Summary ensemble"),
        "/plugin" => () -> inspect(solve(CellProblem(), CellMC()); title = "Cell model of another package"),
        "/plugin-live" => () -> inspect(CellProblem(), CellMC(); title = "Live cell model", plots = [LatticeSpec(), TimeseriesSpec()]),
    )
end

# `only`: the routes to serve, for a quicker start when some are enough (default: all).
function serve_fixtures(port::Integer; host = "127.0.0.1", only = nothing)
    asked(route) = only === nothing || route in only
    views = Dict(route => make() for (route, make) in fixture_views() if asked(route))
    server = SciMLInspector.Bonito.Server(host, Int(port))
    for (route, v) in views
        SciMLInspector.Bonito.route!(server, route => v.app)
    end
    any(asked, ("/notebook", "/notebook-live")) && run_cell!()
    pages = ("/notebook" => notebook_page, "/notebook-live" => () -> notebook_page(live_cell_html(); above = 3000), "/embed" => embed_page, "/book" => book_page)
    for (route, make) in pages
        asked(route) && SciMLInspector.Bonito.route!(server, route => make())
    end
    return server, views
end

if abspath(PROGRAM_FILE) == @__FILE__
    port = length(ARGS) >= 1 ? parse(Int, ARGS[1]) : 9384
    server, views = serve_fixtures(port; only = length(ARGS) >= 3 ? split(ARGS[3], ',') : nothing)
    # Bonito silently falls back to the next free port when `port` is taken: report the
    # port actually bound
    actual = server.port
    actual == port || @warn "port $port busy; serving on $actual"
    if length(ARGS) >= 2
        routes = join(["\"$(r)\"" for r in sort!(collect(keys(views)))], ",")
        write(ARGS[2], "{\"base\":\"http://127.0.0.1:$actual\",\"routes\":[$routes]}")
    end
    println("serving on http://127.0.0.1:$actual")
    flush(stdout)
    wait(Condition())
end
