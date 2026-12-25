# Solving in the background.

"""
    Resolver(adapter; parent = :A, on_result = identity, time_limit = 30, patience = 0.15, lock = ReentrantLock())

Solves the run of `adapter` again in the background, one solve at a time. `request!` asks for new
values and returns at once; a newer request replaces one that waits. A running solve that a newer
request has made outdated may finish within `patience` seconds of its start, so that a dragged slider
shows results on the way, and is stopped after that. Every solve is stopped after `time_limit` seconds.

`on_result(outcome)` gets each `ResolveOutcome`, except those stopped for a newer request, on a
task of the thread that made the request. It and the listeners of the observables run while
`resolver.lock` is held; the page gives the lock it uses for its own state. Observables:

- `status`: `:idle`, `:checking` (the unchanged problem is being solved), `:solving`, `:unavailable`, or the
  status of the last outcome;
- `message`: why the status is not `:done`;
- `availability`: `resolve_availability`, updated after the check;
- `duration`: seconds the last finished solve took, without the time Julia spent compiling, `NaN` before.

`cancel!` stops the running solve, `close` also refuses later requests.
"""
mutable struct Resolver
    const adapter::SolutionAdapter
    const parent::Symbol
    const on_result::Any
    const time_limit::Float64
    const patience::Float64
    const lock::ReentrantLock            # held while results are handed over
    const status::Observable{Symbol}
    const message::Observable{String}
    const availability::Observable{Availability}
    const duration::Observable{Float64}
    # the fields below are only used while `guard` is held, never across a solve or a listener
    const guard::ReentrantLock
    pending::Any                         # edits of the newest request that has not started, or `nothing`
    check::Bool                          # the unchanged problem is to be solved
    generation::Int                      # number of the newest request
    signal::Union{Nothing, StopSignal}   # of the running solve
    started::Float64
    checking::Bool
    active::Bool                         # a task is working
    recent::Vector{Float64}              # last durations, three at most
    closed::Bool
end
function Resolver(a::SolutionAdapter; parent::Symbol = :A, on_result = identity, time_limit::Real = 30, patience::Real = 0.15, lock::ReentrantLock = ReentrantLock())
    _obstacle(_root(a)) === nothing && resolve_symbols(a)      # cached now, because requests may come from several threads
    return Resolver(
        a, parent, on_result, Float64(time_limit), Float64(patience), lock,
        Observable(:idle), Observable(""), Observable(resolve_availability(a)), Observable(NaN),
        ReentrantLock(), nothing, false, 0, nothing, 0.0, false, false, Float64[], false
    )
end

Base.isopen(r::Resolver) = !r.closed

"""
    is_busy(resolver) -> Bool

Whether a solve is running or waiting.
"""
is_busy(r::Resolver) = @lock r.guard r.active

"""
    follows_drag(resolver) -> Bool

Whether solves are quick enough to run while a slider is dragged, rather than on release: one of the last three took
less than 0.1 s, so a single pause of the computer does not count.
"""
follows_drag(r::Resolver) = @lock r.guard !isempty(r.recent) && minimum(r.recent) < 0.1

"""
    check!(resolver) -> resolver

Solve the unchanged problem in the background (`baseline_check`), unless that is done.
"""
function check!(r::Resolver)
    _obstacle(_root(r.adapter)) === nothing || return r
    @lock r.guard begin
        r.closed && return r
        r.check = true
        _start!(r)
    end
    return r
end

"""
    request!(resolver, edits) -> Int

Ask for the run with `edits` ([`plan_resolve`](@ref)), all relative to the run of the resolver: no edits
mean that run itself. Returns the number of the request. Throws an `ArgumentError` for a name or value
that cannot be used. The unchanged problem is solved first where that is needed.
"""
function request!(r::Resolver, edits)
    why = _obstacle(_root(r.adapter))
    why === nothing || throw(ArgumentError(why))
    edits = collect(Pair{Symbol, Any}, (Symbol(k) => v for (k, v) in (edits isa NamedTuple ? pairs(edits) : edits)))
    _edit_events(r.adapter, edits)
    return @lock r.guard begin
        r.closed && throw(ArgumentError("this view is closed"))
        r.pending = edits
        r.signal === nothing || r.checking || stop!(r.signal; at = r.started + r.patience)
        r.generation += 1
        _start!(r)
        r.generation
    end
end

"""
    cancel!(resolver) -> resolver

Stop the running solve and drop the one that waits.
"""
function cancel!(r::Resolver)
    @lock r.guard begin
        r.pending, r.check = nothing, false
        r.signal === nothing || stop!(r.signal)
    end
    return r
end

function Base.close(r::Resolver)
    @lock r.guard (r.closed = true)
    cancel!(r)
    return nothing
end

"""
    wait(resolver)

Wait until no solve is running or waiting. Not from `on_result` or a listener.
"""
Base.wait(r::Resolver) = (while is_busy(r); sleep(0.002); end; nothing)

# The working task lives only while there is something to do, on the thread of the request.
function _start!(r::Resolver)
    r.active && return nothing
    r.active = true
    @async try
        while (job = _next_job!(r)) !== nothing
            _work!(r, job)
        end
    catch e
        @lock r.guard (r.active, r.signal) = (false, nothing)
        @warn "SciMLInspector could not hand over a result" exception = (e, catch_backtrace())
    end
    return nothing
end

function _next_job!(r::Resolver)
    return @lock r.guard begin
        r.signal, r.checking = nothing, false
        if r.closed || (r.pending === nothing && !r.check)
            r.active = false
            return nothing
        end
        r.checking = _root(r.adapter).resolving.baseline === nothing && (r.check || needs_baseline(r.adapter))
        r.check = false
        r.started = time()
        r.signal = StopSignal(; r.time_limit)
        edits = r.pending
        r.checking || (r.pending = nothing)
        (; r.checking, edits, r.generation, r.signal)
    end
end

function _work!(r::Resolver, job)
    if job.checking
        _tell!(r, :checking)
        b, running = _elsewhere(() -> baseline_check(r.adapter; job.signal))
        b === nothing && return _tell!(r, :cancelled, "stopped")
        av = resolve_availability(r.adapter)
        waiting = @lock r.guard begin
            av.ok || (r.pending = nothing)
            r.pending !== nothing
        end
        return _hand_over!(r) do
            isfinite(b.duration) && b.status !== :timeout && _note_duration!(r, min(b.duration, running))
            r.availability[] = av
            waiting || _set_status!(r, av.ok ? :idle : :unavailable, av.reason)
        end
    end
    job.edits === nothing && return nothing
    av = resolve_availability(r.adapter)
    av.ok || return _tell!(r, :unavailable, av.reason)
    plan = plan_resolve(r.adapter, job.edits; r.parent)
    _tell!(r, :solving)
    o, running = _elsewhere(() -> resolve_run(plan; job.signal))
    # an outdated run is still worth showing while the newer one is on its way, an outdated failure is not
    outdated = @lock r.guard r.generation != job.generation
    outdated && o.status !== :done && return nothing
    return _hand_over!(r) do
        o.status === :done && !isempty(plan.edits) && _note_duration!(r, min(o.duration, running))
        r.on_result(o)
        _set_status!(r, o.status, o.message)
    end
end

# `(result, seconds without compilation)`. Results still arrive on this task, so listeners never run on the thread of
# the solver. The compilation counted here is that of the whole call, so it is taken from the time of the whole call.
_elsewhere(f) = (x = fetch(Threads.@spawn @timed f()); (x.value, x.time - x.compile_time))

function _hand_over!(f, r::Resolver)
    @lock r.lock begin
        isopen(r) && f()
    end
    return nothing
end
_tell!(r::Resolver, status::Symbol, message::AbstractString = "") = _hand_over!(() -> _set_status!(r, status, message), r)
function _note_duration!(r::Resolver, seconds::Real)
    s = max(Float64(seconds), 0.0)
    @lock r.guard begin
        push!(r.recent, s)
        length(r.recent) > 3 && popfirst!(r.recent)
    end
    r.duration[] = s
    return nothing
end
function _set_status!(r::Resolver, status::Symbol, message::AbstractString)
    r.message[] == message || (r.message[] = message)
    r.status[] === status || (r.status[] = status)
    return nothing
end
