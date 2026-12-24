# Scripts of live items.

# Keywords that only choose what is stored, not what is computed; `seed` is recorded separately.
const _SAVING_OPTIONS = (:save_everystep, :dense, :calck, :saveat, :save_on, :save_start, :save_end, :save_idxs, :progress, :progress_steps, :timeseries_errors, :verbose, :seed)

# (package, code) of a solver keyword value, or `nothing` when it cannot be written as code.
_option_code(v::Union{Bool, Real, Symbol}) = (nothing, v isa Symbol ? repr(v) : _lit(v))
_option_code(v::AbstractVector{<:Real}) = length(v) <= MAX_LITERAL_ELEMENTS ? (nothing, _lit(v)) : nothing
_option_code(::Any) = nothing
function _option_code(v::SciMLBase.DAEInitializationAlgorithm)
    nm = string(nameof(typeof(v)))
    parentmodule(typeof(v)) === SciMLBase && return (nothing, "SciMLBase.$nm()")
    i = findfirst(c -> isdefined(Main, Symbol(c)), ["DifferentialEquations", "OrdinaryDiffEq"])
    pkg = i === nothing ? "OrdinaryDiffEqNonlinearSolve" : ["DifferentialEquations", "OrdinaryDiffEq"][i]
    return ("$pkg: $nm", "$nm()")
end

"""
    options_faithfulness(adapter, options) -> Faithfulness

Whether the solver and its keywords can be written as code.
"""
function options_faithfulness(a::IntegratorAdapter, options::NamedTuple)
    (a.prob === nothing || a.alg === nothing) &&
        return Faithfulness(NotReproducible; caveats = ["the problem or the algorithm of this integrator is unknown"])
    return combine(_named_options_faithfulness(options), _solver_faithfulness(last(_alg_code(a.alg))))
end

# A script names what it cannot write down: like the problem, such options have to be there.
_named_options(options::NamedTuple) = Symbol[k for (k, v) in pairs(options) if !(k in _SAVING_OPTIONS) && v !== nothing && _option_code(v) === nothing]
function _named_options_faithfulness(options::NamedTuple)
    names = _named_options(options)
    isempty(names) && return Faithfulness(Exact)
    return Faithfulness(Exact; caveats = ["expects the solver options $(join(names, ", ")) of the run in `options`, such as `options = (; $(names[1]) = ...)`"])
end
# An option of the solver object that is not in the script can change the numbers; an algorithm that is expected by name cannot.
_solver_faithfulness(note::AbstractString) = isempty(note) ? Faithfulness(Exact) : Faithfulness(startswith(note, "expects") ? Exact : Unverified; caveats = [note])

# `(packages, keywords, stops, callback)`. A callback may keep data, so every solve gets a copy.
function _options_code(options::NamedTuple)
    pkgs, kws, tstops, callback = String[], String[], nothing, nothing
    for (k, v) in pairs(options)
        (k in _SAVING_OPTIONS || v === nothing) && continue
        pc = _option_code(v)
        pc = pc === nothing ? (nothing, k === :callback ? "deepcopy(options.callback)" : "options.$k") : pc
        pc[1] === nothing || push!(pkgs, pc[1])
        k === :tstops ? (tstops = pc[2]) : k === :callback ? (callback = pc[2]) : push!(kws, "$k = $(pc[2])")
    end
    return pkgs, kws, tstops, callback
end

"""
    export_event(event, adapter) -> Union{Nothing, Vector{String}}

Statements that replay `event` on a variable `integrator`, or `nothing` when the event type has no
exporter (the script then carries a comment and the item is reproducible only from the event on).
"""
export_event(::AbstractProvenanceEvent, ::AbstractRunAdapter) = nothing
export_event(::Union{Reinitialized, HistoryTrimmed}, ::AbstractRunAdapter) = String[]
function export_event(e::ParameterEdit, a::AbstractRunAdapter)
    k, v = e.desc.key, _lit(e.new)
    if k.mode === :sii
        root = _symbolic_export_root(a)
        sym = root === nothing ? repr(_sym_name(k.ref)) : symbol_code(root, k.ref)
        return ["integrator.ps[$sym] = $v"]
    elseif k.mode === :index
        p = parameters_of(a)
        return p isa AbstractVector && (ismutable(p) || _has_items(p)) ? ["integrator.p[$(k.ref)] = $v"] :
            ["integrator.p = Base.setindex(integrator.p, $v, $(k.ref))"]
    elseif k.mode === :field
        return ["integrator.p = merge(integrator.p, (; $(k.ref) = $v))"]
    end
    return ["integrator.p = $v"]
end
export_event(e::StateEdit, a::AbstractRunAdapter) = _component_code("integrator.u", e, state_at(a, frame_count(a)))

function _component_code(var::AbstractString, e::StateEdit, u)
    u isa Number && return ["$var = $(_lit(e.new[end]))"]
    (ismutable(u) || _has_items(u)) && return ["$var[$k] = $(_lit(v))" for (k, v) in zip(e.indices, e.new)]
    return ["$var = Base.setindex($var, $(_lit(v)), $k)" for (k, v) in zip(e.indices, e.new)]
end

# One solved piece of a provenance chain, parents first.
struct ExportSegment
    name::String
    source::AbstractSource
    start::RunStart
    events::Vector{AbstractProvenanceEvent}   # after the start, before `t1`
    t1::Float64
end

# Callbacks that keep data or a schedule, or that set themselves up at the start, only do the same again in one solve from the beginning.
# So a script of a fork then solves its parent with the edits of the fork, and does not start at the fork. Not for noise,
# which such a solve would draw anew anyway, and not where the state was changed at an event: a solver may find the event after the change.
function _solves_from_beginning(a::IntegratorAdapter, prov::Provenance)
    prov.source isa ForkSource && !_is_random(a.prob) || return false
    any(c -> _has_schedule(c, a.storage) || !isempty(_mutable_data(c)) || _plain(c.initialize) !== SciMLBase.INITIALIZE_DEFAULT, _own_callbacks(a.integ)) || return false
    while prov.source isa ForkSource
        s = prov.source
        _replayable(s.parent_provenance) || return false
        prov.start.event === nothing || !any(e -> e isa StateEdit, s.edits) || return false
        prov = s.parent_provenance
    end
    return prov.start !== nothing && prov.start.t == Float64(_inner_problem(a.prob).tspan[1])
end

function _whole_run(name, prov::Provenance, t1::Real)
    events, options, p = prov.events, prov.start.options, prov
    while p.source isa ForkSource
        events = [p.source.parent_provenance.events; p.source.edits; events]
        p = p.source.parent_provenance
    end
    s = p.start
    start = RunStart(s.t, s.u, s.p, s.seed, merge(s.options, options), s.event, s.stops)
    return ExportSegment(string(name), prov.source, start, events, Float64(t1))
end

function _export_chain(name, prov::Provenance, t1::Real)
    s = prov.source
    start = prov.start
    own = ExportSegment(string(name), s, start, prov.events, Float64(t1))
    (s isa ForkSource && _replayable(s.parent_provenance)) || return [own]
    return [_export_chain(s.parent, s.parent_provenance, s.t); own]
end

_replayable(p::Provenance) = provenance_faithfulness(p).level < FromTime

# The start of a run whose log has events without an exporter: the recorded frame right after the
# last of them, with the edits that followed.
function _start_after_opaque(prov::Provenance, a::IntegratorAdapter)
    ts = [event_time(e) for e in prov.events if export_event(e, a) === nothing]
    isempty(ts) && return prov
    i = frame_at(a, TimeCursor(_runs_backwards(a.integ) ? minimum(ts) : maximum(ts)))
    i === nothing && (i = 1)
    start = RunStart(a.ts[i], a.us[i], a.ps[i], nothing, prov.start.options)
    return Provenance(NotebookSource(), start, filter(e -> _is_before(a.integ, a.ts[i], event_time(e)), prov.events))
end

function _segments(it::LiveBranchItem)
    a, tf = it.adapter, tspan_end(it.adapter.integ)
    t1, prov = isfinite(tf) ? tf : a.integ.t, _start_after_opaque(it.provenance, a)
    return _solves_from_beginning(a, prov) ? [_whole_run(it.id, prov, t1)] : _export_chain(it.id, prov, t1)
end
function export_packages(it::LiveBranchItem, a::IntegratorAdapter)
    pkgs = reduce(vcat, (_options_code(s.start.options)[1] for s in _segments(it)); init = first(_alg_code(a.alg)))
    # edits of a jump problem reset its jumps by name
    return a.prob isa SciMLBase.AbstractJumpProblem ? [pkgs; "JumpProcesses"] : pkgs
end

function export_solve(io::IO, it::LiveBranchItem, a::IntegratorAdapter)
    a.prob === nothing && return false
    algcode, prev, segs = _alg_code(a.alg)[2], nothing, _segments(it)
    for s in segs
        _export_segment(io, a, s, prev, s === segs[end], algcode)
        prev = s
    end
    return true
end

function export_item(io::IO, it::LiveBranchItem, ctx::ExportContext)
    a, segs = it.adapter, _segments(it)
    _print_header(io, it, a, item_faithfulness(it), export_packages(it, a))
    export_solve(io, it, a)
    last_edits = ParameterEdit[e for e in segs[end].events if e isa ParameterEdit && _is_before(a.integ, segs[end].start.t, e.t)]
    _export_view(io, a, Float64(a.integ.t), ctx, last_edits)
    return nothing
end

function _export_segment(io::IO, a::IntegratorAdapter, s::ExportSegment, prev, final::Bool, algcode)
    probv, solv = final ? ("prob_export", "sol") : ("prob_$(s.name)", "sol_$(s.name)")
    pv = final ? "p_patch" : "p_$(s.name)"
    t0 = s.start.t
    println(io, "# --- $(s.name): $(source_label(s.source))")
    # edits made before the first step belong to the start
    at_start = filter(e -> !_is_before(a.integ, t0, event_time(e)), s.events)
    # what was done to a parent at the fork time itself is part of the fork's start
    later = sort!(filter(e -> _is_before(a.integ, t0, event_time(e)) && (final || _is_before(a.integ, event_time(e), s.t1)), s.events); by = event_time, rev = _runs_backwards(a.integ), alg = MergeSort)
    u, p = _copy_state(s.start.u), s.start.p
    for e in at_start
        e isa ParameterEdit && (p = _with_param(index_provider(a), p, e.desc.key, e.new))
        e isa StateEdit && foreach((k, v) -> (u = _with_component(u, k, v)), e.indices, e.new)
    end
    pdef, pkw = _p_remake_code(a, p; var = pv)
    pdef === nothing || println(io, pdef)
    kws = String[]
    push!(kws, "u0 = " * _start_state(io, a, s, prev, u, at_start))
    _is_implicit_dae(a.prob) && prev !== nothing && push!(kws, "du0 = copy(sol_$(prev.name)(sol_$(prev.name).t[end], Val{1}))")
    push!(kws, "tspan = ($(_lit(t0)), $(_lit(s.t1)))")
    pkw === nothing || push!(kws, pkw)
    # the start is complete: the initial equations of the model must not change it
    isempty(_without_initialization(a.prob)) || _u0_code(a, u) === nothing || push!(kws, "build_initializeprob = false")
    if _is_dde(a.prob)
        if prev !== nothing
            _print_history(io, s.name, prev)
            push!(kws, "h = h_$(s.name)")
        elseif t0 > a.prob.tspan[1]
            println(io, "# the history before t = $(_lit(t0)) is not reproduced: `prob.h` is used instead")
        end
    end
    println(io, "$probv = remake(prob; ", join(kws, ", "), ")")
    _, skws, tstops, callback = _options_code(s.start.options)
    # the edits below would replace the stops that the problem brings itself
    tstops === nothing && !isempty(later) && (tstops = _problem_stops(a.prob, probv))
    if !isempty(s.start.stops)
        tstops === nothing && (tstops = _problem_stops(a.prob, probv))
        tstops = tstops === nothing ? _lit(s.start.stops) : "vcat($tstops, $(_lit(s.start.stops)))"
    end
    s.start.seed === nothing || push!(skws, "seed = $(repr(s.start.seed))")
    if isempty(later) || all(e -> export_event(e, a) == String[], later)
        (haskey(s.start.options, :tstops) || !isempty(s.start.stops)) && tstops !== nothing && push!(skws, "tstops = $tstops")
        callback === nothing || push!(skws, "callback = $callback")
        _print_solve(io, s, solv, probv, algcode, skws)
    else
        times = _print_edits(io, a, s.name, later)
        push!(skws, callback === nothing ? "callback = edits_$(s.name)" : "callback = CallbackSet($callback, edits_$(s.name))", tstops === nothing ? "tstops = $times" : "tstops = vcat($tstops, $times)")
        # the callback changes `p` in place, so the solve gets its own copy of the problem
        _print_solve(io, s, solv, "deepcopy($probv)", algcode, skws)
    end
    return nothing
end

# A run that starts at an event says so to the solver, which could find the same event once more otherwise.
function _print_solve(io::IO, s::ExportSegment, solv, probv, algcode, skws)
    ev = s.start.event
    ev === nothing && return println(io, "$solv = ", _solve_call(probv, algcode, skws))
    I = "integrator_$(s.name)"
    println(io, "$I = ", _solve_call(probv, algcode, skws; f = "init"))
    println(io, "# this run starts right after an event, which the solver must not find again")
    println(io, "$I.event_last_time, $I.vector_event_last_time, $I.last_event_error = $(ev.callback), $(ev.item), $(_lit(ev.error))")
    any(!iszero, ev.mask) && println(io, "$I.callback_cache.simultaneous_events .= $(Int.(ev.mask))")
    println(io, "$solv = solve!($I)")
    return nothing
end

function _problem_stops(prob, var)
    P = prob isa SciMLBase.AbstractJumpProblem ? "$var.prob" : var
    inner = _inner_problem(prob)
    stops = hasproperty(inner, :kwargs) ? get(inner.kwargs, :tstops, nothing) : nothing
    return stops === nothing ? nothing : stops isa Union{Number, AbstractArray, Tuple} ? "$P.kwargs[:tstops]" : "$P.kwargs[:tstops]($P.p, $P.tspan)"
end

# Code for the start state: the end of the parent run with the edits made at the fork, or the
# recorded values. Stochastic runs use the recorded values where they fit, because replaying the
# parent's noise is not verified, and so do runs with callbacks, where a parent solved up to
# the time of an event can stop before it.
_records_start(a::IntegratorAdapter) = _is_random(a.prob) || !isempty(_all_callbacks_of(a.integ))
function _start_state(io::IO, a::IntegratorAdapter, s::ExportSegment, prev, u, at_start)
    if prev !== nothing
        lit = _records_start(a) ? _u0_code(a, u) : nothing
        lit === nothing || return lit
        edits = StateEdit[e for e in prev.events if e isa StateEdit && !_is_before(a.integ, e.t, prev.t1)]
        append!(edits, StateEdit[e for e in s.source.edits if e isa StateEdit], StateEdit[e for e in at_start if e isa StateEdit])
        isempty(edits) && return "copy(sol_$(prev.name).u[end])"
        v = "u0_$(s.name)"
        println(io, "$v = copy(sol_$(prev.name).u[end])")
        foreach(e -> foreach(l -> println(io, l), _component_code(v, e, u)), edits)
        return v
    end
    lit = _u0_code(a, u)
    lit === nothing || return lit
    v = "u0_$(s.name)"
    println(io, "$v = copy($(_problem_code(a.prob)).u0)  # state not written out")
    for e in at_start
        e isa StateEdit && foreach(l -> println(io, l), _component_code(v, e, u))
    end
    return v
end

function _print_history(io::IO, name, prev::ExportSegment)
    P, S, t0 = "prob_$(prev.name)", "sol_$(prev.name)", _lit(prev.start.t)
    println(io, "# the past of $name: $(prev.name)'s trajectory, and $(prev.name)'s own history before t = $t0")
    println(io, "h_$name(p, t; idxs = nothing) = t >= $t0 ? $S(t; idxs) : idxs === nothing ? $P.h(p, t) : $P.h(p, t; idxs)")
    println(io, "h_$name(out, p, t; idxs = nothing) = t >= $t0 ? $S(out, t; idxs) : idxs === nothing ? $P.h(out, p, t) : $P.h(out, p, t; idxs)")
    return nothing
end

function _print_edits(io::IO, a::IntegratorAdapter, name, events)
    events = filter(e -> export_event(e, a) != String[], events)
    times = unique(event_time.(events))
    println(io, "# edits made while steering, replayed at the times they were made")
    println(io, "edit_times_$name = $(_lit(times))")
    println(io, "function apply_edits_$name(integrator)")
    for (i, t) in enumerate(times)
        println(io, "    ", i == 1 ? "if" : "elseif", " integrator.t == $(_lit(t))")
        for e in events
            event_time(e) == t || continue
            code = export_event(e, a)
            code === nothing ? println(io, "        # not replayed: ", event_label(e)) :
                foreach(((j, l),) -> println(io, "        ", l, j == 1 ? "  # $(event_label(e))" : ""), enumerate(code))
        end
    end
    println(io, "    end")
    a.prob isa SciMLBase.AbstractJumpProblem && println(io, "    JumpProcesses.reset_aggregated_jumps!(integrator)  # new rates")
    _is_partitioned(a.integ) && println(
        io, "    # symplectic solvers do not compute the derivative again after a change\n    ",
        SciMLBase.isinplace(a.integ.f) ? "integrator.f(integrator.fsallast, integrator.u, integrator.p, integrator.t)" : "integrator.fsallast = integrator.f(integrator.u, integrator.p, integrator.t)"
    )
    println(io, "    return nothing")
    println(io, "end")
    println(io, "edits_$name = DiscreteCallback((u, t, integrator) -> t in edit_times_$name, apply_edits_$name)")
    return "edit_times_$name"
end

# Reproduce the inspected sampling: a uniform grid as `saveat = Δt`, otherwise the saved times
# themselves when the solution was not dense (dense adaptive solutions resample identically).
function _saveat_code(sol; from_start::Bool = true)
    ts = Float64.(sol.t)
    n = length(ts)
    from_start || n > 500 || return "saveat = $(_lit(ts))"
    n >= 3 || return nothing
    dt = diff(ts)
    h = dt[1]
    if from_start && h > 0 && all(x -> isapprox(x, h; rtol = 1.0e-6), dt[1:(end - 1)]) && dt[end] <= h * (1 + 1.0e-6)
        return "saveat = $(_lit(h))"
    end
    hasproperty(sol, :dense) && sol.dense && return nothing
    n <= 500 && return "saveat = $(_lit(ts))"
    return "# the original solution was saved at $n irregular times: pass the same `saveat` to reproduce them"
end

function _export_run(io::IO, ::AbstractItem, a::SummaryRunAdapter, ctx::ExportContext)
    println(io, "# SciMLInspector export (summary metrics: $(a.title))")
    good = [(n, v) for (n, v) in zip(a.names, a.values) if _is_ident(n)]
    println(io, "metrics = (; ", join(["$n = $(_lit(v))" for (n, v) in good], ", "), ")")
    if ctx.plot
        println(io, "using CairoMakie")
        println(io, "fig = Figure(; size = (760, 480))")
        println(io, "ax = Axis(fig[1, 1]; xticks = (1:length(metrics), collect(string.(keys(metrics)))))")
        println(io, "barplot!(ax, 1:length(metrics), collect(Float64, values(metrics)))")
        println(io, "save(\"sciml_inspector_summary.png\", fig)")
    end
    return nothing
end
