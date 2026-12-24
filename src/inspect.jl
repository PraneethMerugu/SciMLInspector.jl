# `inspect` for every kind of input.

function _inspect(
        @nospecialize(make_adapters);
        title::AbstractString = "SciML Inspector",
        theme = nothing,
        size::Union{Nothing, Tuple{Integer, Integer}} = nothing,
        stride::Integer = 1,
        bind = :auto,
        set_bind = nothing,
        workspace::Union{Nothing, WorkspaceSpec} = nothing,
        keywords...,
    )
    stride >= 1 || throw(ArgumentError("stride must be a positive integer"))
    unknown = setdiff(keys(keywords), fieldnames(WorkspaceSpec))
    isempty(unknown) || throw(ArgumentError("unknown keyword(s) $(join(unknown, ", ")); a view takes title, theme, size, stride, bind, set_bind, workspace, $(join(fieldnames(WorkspaceSpec), ", "))"))
    asked = (; workspace, keywords = NamedTuple(keywords), theme = host_theme(theme))
    full = size === nothing            # as wide as the page; the figure starts at 760 px and follows its container
    size = something(size, (760, 640))
    w = host_width(size[1])
    memory, cell_key = cell_workspace(asked)
    runs = RunMaker(make_adapters)
    opts = ViewOptions(
        title, host_theme(theme), theme === nothing, (w, Int(size[2])), full ? nothing : w, asked, memory, stride, ParamBinding[], set_bind
    )
    parts0 = build_parts(runs, opts)
    # host controls are resolved now, while the host cell context is active
    parts0.controller === nothing || append!(opts.binds, resolve_bindings(parts0.state.adapter, bind))
    attach_bindings!(parts0, opts)
    build = () -> attach_bindings!(build_parts(runs, opts), opts)
    render = session_renderer(parts0, build, opts)
    favicon = isfile(_FAVICON_PATH) ? Bonito.Asset(_FAVICON_PATH) : nothing
    app = Bonito.App(render; title = opts.title, favicon)
    cell = in_slate_cell() ? open_cell_page(render, cell_key; opts.title, background = parts0.state.theme[].bg, height = size[2] + 160, favicon) : nothing
    view = InspectorView(parts0.state, parts0.figure, parts0.controller, app, cell, build, render, Threads.Atomic{Bool}(false))
    register_host_cleanup!(() -> close(view))
    return view
end

"""
    inspect(sol; prob = sol.prob, invariants = String[], solve_kwargs = nothing, resolve = nothing, kwargs...)
    inspect(prob, sol; kwargs...)
    inspect(sol, others...; invariants = String[], kwargs...)       # several runs of one model
    inspect(prob, alg; init_kwargs = (;), max_history = 20_000, invariants = String[], kwargs...)
    inspect(prob; kwargs...)                       # live, default algorithm
    inspect(integrator; kwargs...)                 # live
    inspect(nonlinear_solution; kwargs...)         # scalar summary
    inspect(adapter::AbstractRunAdapter, others...; kwargs...)

Open an interactive inspector. Common keywords: `title`, `theme` (`:dark`, `:light`, a registered theme name, or an `InspectorTheme`; default: the host notebook theme, else `:dark`; in a BonitoBook the light or dark theme of the book, also when it switches), `size`
(largest width and least height; default: as wide as the page), `stride` (live steps per Step/frame).

What the view shows is set with the keywords of [`WorkspaceSpec`](@ref): `plots` (1 to 4 specs such as
`[PhaseSpec(; idxs = (:x, :z)), TimeseriesSpec(; idxs = [:x, "x + z"])]`; default: [`default_workspace`](@ref)),
`layout`, `items`, `cursor`, `selection` and so on, or with `workspace` for a whole spec. "Export Workspace"
and [`workspace_code`](@ref) write this call for the current arrangement. A reloaded page, or a notebook
cell that runs again with the same workspace keywords, opens the way it was left.

A finished solution is solved again when a parameter or an initial value is changed. It does not store the
options of its `solve` call, so give them with `solve_kwargs = (; reltol = 1e-8, callback = cb)`, or give a
function with `resolve = prob -> solve(prob, Tsit5(); reltol = 1e-8)`. Without them the options are assumed,
and used only if they reproduce the run. For several solutions, either applies to all of them, or is a tuple
with one entry per solution. Pass a problem with jumps as `inspect(jump_prob, sol)`.

Several solutions are shown together as runs `A`, `B`, ... on one clock. They must have the same states
and observed quantities; their parameters, times and solvers may differ.

A live view takes `bind`, which lets controls of the page steer parameters: `bind = (; a = slider)` or
`[:a => slider, :b => observable]`, see `resolve_bindings`.

Returns an [`InspectorView`](@ref): display it, [`serve`](@ref) it, or put it into a Bonito page
(`DOM.div(view)`); a live run in such a page ends when its place in the page is gone. In a KaimonSlate cell
(`task_local_storage(:slate_ctx)`) it is shown in an iframe, whose page comes from Bonito's own server.
"""
function inspect(sol::SciMLBase.AbstractTimeseriesSolution; prob = sol.prob, invariants = String[], solve_kwargs = nothing, resolve = nothing, kwargs...)
    resolving = ResolveSettings(solve_kwargs, resolve)
    return _inspect(() -> SolutionAdapter(sol; prob, invariants, resolving); kwargs...)
end

function inspect(sol::SciMLBase.AbstractTimeseriesSolution, sol2::SciMLBase.AbstractTimeseriesSolution, sols::SciMLBase.AbstractTimeseriesSolution...; invariants = String[], solve_kwargs = nothing, resolve = nothing, kwargs...)
    all_sols = (sol, sol2, sols...)
    settings = [ResolveSettings(_of_run(solve_kwargs, i, length(all_sols)), _of_run(resolve, i, length(all_sols))) for i in eachindex(all_sols)]
    make = () -> [SolutionAdapter(s; invariants, resolving) for (s, resolving) in zip(all_sols, settings)]
    _check_same_quantities(make())
    return _inspect(make; kwargs...)
end

# one value for all runs, or a tuple or vector with one per run
_of_run(x, ::Int, ::Int) = x
function _of_run(xs::Union{Tuple, AbstractVector}, i::Int, n::Int)
    length(xs) == n || throw(ArgumentError("`solve_kwargs` and `resolve` need one entry per solution: got $(length(xs)) for $n"))
    return xs[i]
end

inspect(prob::SciMLBase.AbstractSciMLProblem, sol::SciMLBase.AbstractTimeseriesSolution; kwargs...) = inspect(sol; prob, kwargs...)
inspect(prob::SciMLBase.AbstractDEProblem, sol::SciMLBase.AbstractTimeseriesSolution; kwargs...) = inspect(sol; prob, kwargs...)

function inspect(
        @nospecialize(prob::SciMLBase.AbstractDEProblem), @nospecialize(alg); init_kwargs = (;), max_history::Integer = 20_000,
        invariants = String[], kwargs...
    )
    # the controller records its own history, so the integrator need not save every step;
    # a delay problem does, because forks and rewinds restart from its dense past,
    # and jump steppers do not take the keyword
    (prob isa SciMLBase.DDEProblem || _piecewise_constant(nothing, prob)) || (init_kwargs = merge((; save_everystep = false), init_kwargs))
    # Integrators alias `prob.p` (and parameter edits are in place), so every session steers
    # its own deep copy: the caller's `prob` and other sessions never see a steered value.
    storage0 = RunStorage()
    # callbacks among the options that keep data are copied as well, together with the problem, which may share it
    keeps = any(c -> !_only_saves(c) && !isempty(_mutable_data(c)), _all_callbacks(get(init_kwargs, :callback, nothing)))
    start(storage) = with_storage(storage) do
        own, kw = keeps ? deepcopy((prob, init_kwargs)) : (deepcopy(prob), init_kwargs)
        solver_call(CommonSolve.init, own, alg; kw...)
    end
    integ0 = start(storage0)
    if !haskey(init_kwargs, :calck) && _integ_option(integ0, :calck) === false
        # without saved steps the solver skips what its interpolant needs, and curves are drawn through it
        init_kwargs = merge(init_kwargs, (; calck = true))
        integ0 = start(empty!(storage0))
    end
    used = Threads.Atomic{Bool}(false)
    factory = function ()
        again = Threads.atomic_cas!(used, false, true)
        storage = again ? RunStorage() : storage0
        integ = again ? start(storage) : integ0
        return _integrator_adapter(integ, prob, alg, NamedTuple(init_kwargs), Int(max_history), String[string(s) for s in invariants], nothing, Symbol[], storage)
    end
    return _inspect(factory; kwargs...)
end

function inspect(prob::SciMLBase.AbstractDEProblem; init_kwargs = (;), kwargs...)
    integ = try
        with_storage(() -> solver_call(CommonSolve.init, prob; init_kwargs...), RunStorage())
    catch e
        e isa InterruptException && rethrow()
        throw(ArgumentError("inspect(prob) could not pick a default algorithm; pass one: inspect(prob, Tsit5()). ($(sprint(showerror, e)))"))
    end
    return inspect(prob, integ.alg; init_kwargs, kwargs...)
end

# The first session steers `integ` itself (the caller handed it over); later sessions steer
# copies. Note that an integrator built with `init(prob, alg)` usually shares `prob.p`.
function inspect(integ::SciMLBase.DEIntegrator; max_history::Integer = 20_000, invariants = String[], kwargs...)
    # the session may be made in another task than the integrator
    seed, storage = deepcopy(integ), _storage_here(integ)
    used = Threads.Atomic{Bool}(false)
    factory = function ()
        i = Threads.atomic_cas!(used, false, true) ? deepcopy(seed) : integ
        return IntegratorAdapter(i; max_history, invariants, storage = deepcopy(storage))
    end
    return _inspect(factory; kwargs...)
end

inspect(sol::SciMLBase.AbstractNonlinearSolution; kwargs...) = _inspect(() -> SummaryRunAdapter(sol); kwargs...)

function inspect(ens::SciMLBase.AbstractEnsembleSolution; probs = nothing, invariants = String[], kwargs...)
    a = ensemble_adapter(ens; probs, invariants)
    return _inspect(() -> a; kwargs...)
end

function inspect(probs::AbstractVector{<:SciMLBase.AbstractSciMLProblem}, ens::SciMLBase.AbstractEnsembleSolution; kwargs...)
    return inspect(ens; probs, kwargs...)
end

function inspect(ep::SciMLBase.EnsembleProblem, ens::SciMLBase.AbstractEnsembleSolution; probs = nothing, invariants = String[], kwargs...)
    a = ensemble_adapter(ep, ens; probs, invariants)
    return _inspect(() -> a; kwargs...)
end

function inspect(sols::AbstractVector{<:SciMLBase.AbstractTimeseriesSolution}; invariants = String[], kwargs...)
    a = ensemble_adapter(sols; invariants)
    return _inspect(() -> a; kwargs...)
end
inspect(metrics::NamedTuple; title::AbstractString = "Summary", kwargs...) = inspect(SummaryRunAdapter(metrics; title); title, kwargs...)
inspect(a::AbstractRunAdapter; adapter_factory = nothing, kwargs...) = _inspect(adapter_factory === nothing ? (() -> a) : adapter_factory; kwargs...)
function inspect(a::AbstractRunAdapter, b::AbstractRunAdapter, rest::AbstractRunAdapter...; kwargs...)
    runs = [a, b, rest...]
    _check_same_quantities(runs)
    return _inspect(() -> runs; kwargs...)
end

"""
    serve(view; host = "127.0.0.1", port = 9384) -> Bonito.Server

Serve an [`InspectorView`](@ref) at `http://host:port/`. Every browser tab gets its own
session state and figure.
"""
serve(v::InspectorView; host::AbstractString = "127.0.0.1", port::Integer = 9384) = Bonito.Server(v.app, String(host), Int(port))
