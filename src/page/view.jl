# The value of `inspect`, and the parts every browser session of it builds for itself.

const _FAVICON_PATH = joinpath(@__DIR__, "..", "..", "assets", "favicon.svg")

"""
    InspectorView

Returned by [`inspect`](@ref). Fields: `state` (the primary
`SessionState` with its `plots`), `figure`, `controller` ([`LiveController`](@ref) or
`nothing`), and `app` (the `Bonito.App`). The primary parts drive the first browser session; every further session
(reload, second tab) builds fresh parts from the same input data. In a KaimonSlate cell the view is shown in an
iframe with a page of its own, and closed when the cell runs again. Inside another Bonito page, such as
`DOM.div(view)` in an app or a BonitoBook cell, it is part of that page.
"""
struct InspectorView
    state::SessionState
    figure::Makie.Figure
    controller::Union{Nothing, LiveController}
    app::Bonito.App
    cell::Union{Nothing, CellView}      # how a notebook cell shows it
    build::Any
    render::Any                         # (session; guest) -> DOM, see `session_renderer`
    closed::Threads.Atomic{Bool}
end

Base.isopen(v::InspectorView) = !v.closed[]

function Base.close(v::InspectorView)
    Threads.atomic_cas!(v.closed, false, true) && return v
    v.cell === nothing || close(v.cell)
    v.controller === nothing ? close_state!(v.state) : close(v.controller)
    return v
end

Base.showable(::MIME"text/html", ::InspectorView) = true
Base.show(io::IO, m::MIME"text/html", v::InspectorView) = show(io, m, v.cell === nothing ? v.app : v.cell)
Base.show(io::IO, ::MIME"text/plain", v::InspectorView) = show(io, v)
function Base.show(io::IO, v::InspectorView)
    a = v.state.adapter
    return print(
        io, "InspectorView(", nameof(typeof(a)), ", plots: ", join((plot_label(ps.kind) for ps in v.state.plots), " + "), ", ",
        frame_count(a), " frame(s)", v.controller === nothing ? "" : ", live", ", open=", isopen(v), ")"
    )
end

# --- per-session parts --------------------------------------------------------------------

# What `inspect` was asked for. One concrete type for all runs, like `RunMaker`: the code that builds a view is
# compiled once, ahead of time, and not again for every type of problem.
struct ViewOptions
    title::String
    theme::Any
    follow_theme::Bool                  # no theme was asked for, so a BonitoBook decides
    size::Tuple{Int, Int}
    width::Union{Nothing, Int}
    asked::Any
    memory::LastWorkspace
    stride::Int
    binds::Vector{ParamBinding}
    set_bind::Any
end

# Makes the adapter or adapters of a new page.
struct RunMaker
    make::Any
end

function build_parts(runs::RunMaker, opts::ViewOptions)
    run = runs.make()
    adapters = run isa AbstractVector ? run : [run]
    saved = _saved(opts.memory.last)
    same = opts.memory.runs === runs
    opts.memory.runs = runs
    parts = saved === nothing ? nothing : try
        kept = same ? saved.kept : SolutionItem[]
        # a live run starts over without its forks, so the names start over too
        made = same && !(first(adapters) isa IntegratorAdapter) ? saved.items_made : 0
        _open_parts(adapters, opts, carry_over(saved.workspace, adapters, kept), saved.theme; kept, made)
    catch e
        e isa InterruptException && rethrow()
        @debug "the last arrangement does not fit this run" exception = (e, catch_backtrace())
        nothing
    end
    parts === nothing && (parts = _open_parts(adapters, opts, asked_workspace(opts.asked, first(adapters)), InspectorTheme(opts.theme)))
    # "Reset" goes back to what the code asked for, also from a restored arrangement
    parts.state.opened = asked_workspace(opts.asked, first(adapters))
    watch_workspace!(opts.memory, parts.state)
    parts.controller === nothing || start_loop!(parts.controller)
    return parts
end

function _open_parts(adapters, opts, w::WorkspaceSpec, theme; kept = SolutionItem[], made::Integer = 0)
    st = SessionState(first(adapters); theme)
    foreach(k -> add_item!(st, SolutionItem(_run_id(k), adapters[k])), 2:length(adapters))
    foreach(it -> add_item!(st, it), kept)
    st.items_made = max(st.items_made, made)
    ctrl = st.adapter isa IntegratorAdapter ? LiveController(st; stride = opts.stride) : nothing
    mount_workspace!(st, w; opts.size)
    return (; state = st, figure = st.figure, controller = ctrl)
end

# The workspace the code asks for: `asked` holds the keywords of `inspect`.
function asked_workspace(asked, a::AbstractRunAdapter)
    asked.workspace === nothing || return WorkspaceSpec(asked.workspace; asked.keywords...)
    return WorkspaceSpec(default_workspace(a); asked.keywords...)
end

# Host control -> live parameter, for every session's controller (headless too).
function attach_bindings!(parts, opts)
    ctrl = parts.controller
    (ctrl === nothing || isempty(opts.binds)) && return parts
    st = parts.state
    cat = inspectable_symbols(st.adapter)
    for b in opts.binds
        i = findfirst(d -> d.kind === :parameter && d.name === b.param, cat)
        i === nothing && continue
        d = cat[i]
        apply = v -> begin
            v isa Real && isfinite(v) || return nothing
            Float64(current_parameter(ctrl, d)) == Float64(v) && return nothing
            try
                set_parameter!(ctrl, d, Float64(v))
            catch e
                e isa InterruptException && rethrow()
                ctrl.last_error[] = "bind $(b.control) → $(d.label): " * short_error(e)
            end
            return nothing
        end
        apply(b.obs[])
        track!(st, on(apply, b.obs))
        write = b.write === nothing && opts.set_bind !== nothing ? x -> opts.set_bind(b.control, x) : b.write
        if write !== nothing
            # rewind, fork or steering another item changed the value: tell the host control
            track!(
                st, on(ctrl.param_version) do _
                    v = Float64(current_parameter(ctrl, d))
                    cur = b.obs[]
                    (cur isa Real && Float64(cur) == v) && return nothing
                    # only values the control can take (in its own type); others leave it as is
                    x = bind_value_for(b, v)
                    x === nothing && return nothing
                    try
                        write(x)
                    catch e
                        e isa InterruptException && rethrow()
                        ctrl.last_error[] = "bind $(b.control): " * short_error(e)
                    end
                    nothing
                end
            )
        end
    end
    return parts
end

# What a page shows: the first one the parts `inspect` made, every other one parts of its own. That also holds
# for the same view shown twice in one page, because a figure can only be in one place. `guest` is the view when
# the page belongs to someone else (`embed.jl`).
function session_renderer(parts0, build, opts)
    first_used = Threads.Atomic{Bool}(false)
    return function (session; guest::Union{Nothing, InspectorView} = nothing)
        is_first = !Threads.atomic_cas!(first_used, false, true) && !parts0.state.closed[]
        parts = is_first ? parts0 : build()
        ctrl = parts.controller
        left = Threads.Atomic{Bool}(false)
        leave!() = begin
            Threads.atomic_cas!(left, false, true) && return nothing
            save_workspace!(opts.memory, parts.state)
            ctrl === nothing || Threads.atomic_sub!(ctrl.clients, 1)
            if !is_first
                ctrl === nothing ? close_state!(parts.state) : close(ctrl)
            elseif ctrl !== nothing
                # nobody can open the page of an embedded run again: end it with its place in the page
                guest === nothing ? pause!(ctrl) : close(guest)
            end
            return nothing
        end
        on(closed -> (closed && leave!(); nothing), session.on_close)
        # An output that was replaced hears of its end only when the next one is replaced too. Its session is
        # marked closed at once, so a run that still advances finds out by itself.
        ctrl === nothing || track!(parts.state, on(_ -> (session.status === Bonito.CLOSED && errormonitor(@async leave!()); nothing), ctrl.render_tick))
        return render_inspector(session, parts, opts; guest = guest !== nothing)
    end
end
