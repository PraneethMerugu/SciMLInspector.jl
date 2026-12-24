# Where a run came from and what was done to it. Exports replay this record.

"""
    RunStart(t, u, p, seed = nothing, options = (;), event = nothing, stops = Float64[])

How a run was started: time, state, parameters, the seed of stochastic runs, the solver
keywords, the `EventMark` of a run that starts at an event, and later stops that callbacks of its parent
had asked for. Holds copies.
"""
struct RunStart
    t::Float64
    u::Any
    p::Any
    seed::Union{Nothing, UInt64}
    options::NamedTuple
    event::Union{Nothing, EventMark}
    stops::Vector{Float64}
end
RunStart(t, u, p, seed = nothing, options = (;), event = nothing) = RunStart(t, u, p, seed, options, event, Float64[])

"""
    AbstractProvenanceEvent

Something that changed a run at a time: `ParameterEdit`, `StateEdit`,
`Reinitialized`, `HistoryTrimmed`, or a plugin's own event. Methods:
`event_time`, [`event_label`](@ref), [`event_faithfulness`](@ref).
"""
abstract type AbstractProvenanceEvent end

"""
    event_time(event) -> Float64

Time of the event. The default reads the field `t`.
"""
event_time(e::AbstractProvenanceEvent) = e.t

"""
    event_label(event) -> String

Short text for the item's source line, such as `"b 1.0 → 0.5"`.
"""
event_label(e::AbstractProvenanceEvent) = string(nameof(typeof(e)))

"""
    event_faithfulness(event) -> Faithfulness

How well an export can replay the event. An event type without an exporter defaults to
`FromTime`: only the run after the event can be written as code.
"""
event_faithfulness(e::AbstractProvenanceEvent) = Faithfulness(
    FromTime; from_t = event_time(e), caveats = ["$(event_label(e)) at t = $(_fmt(event_time(e))) has no exporter"]
)

"""
    ParameterEdit(t, desc, old, new)

Parameter `desc` changed from `old` to `new` at time `t`.
"""
struct ParameterEdit <: AbstractProvenanceEvent
    t::Float64
    desc::SymbolDescriptor
    old::Real
    new::Real
end
event_label(e::ParameterEdit) = "$(e.desc.label) $(_fmt(e.old)) → $(_fmt(e.new))"
event_faithfulness(::ParameterEdit) = Faithfulness(Exact)

"""
    StateEdit(t, indices, old, new, label)

State components (linear `indices`) set from `old` to `new` at time `t`.
"""
struct StateEdit <: AbstractProvenanceEvent
    t::Float64
    indices::Vector{Int}
    old::Vector{Float64}
    new::Vector{Float64}
    label::String
    function StateEdit(t::Real, indices, old, vals, label::AbstractString)
        length(indices) == length(old) == length(vals) ||
            throw(ArgumentError("StateEdit needs one old and one new value per index"))
        return new(Float64(t), collect(Int, indices), collect(Float64, old), collect(Float64, vals), String(label))
    end
end
event_label(e::StateEdit) = e.label
event_faithfulness(::StateEdit) = Faithfulness(Exact)

"""
    Reinitialized(t, method, max_change = nothing; exact = true)

The solver state was rebuilt at `t`, for example algebraic states re-solved by `method` with
the largest change `max_change`. `exact = false` marks a restart that draws new noise.
"""
struct Reinitialized <: AbstractProvenanceEvent
    t::Float64
    method::String
    max_change::Union{Nothing, Float64}
    exact::Bool
end
Reinitialized(t::Real, method::AbstractString, max_change = nothing; exact::Bool = true) =
    Reinitialized(Float64(t), String(method), max_change === nothing ? nothing : Float64(max_change), exact)
event_label(e::Reinitialized) = e.max_change === nothing ? e.method : "$(e.method) (max Δ $(_fmt(e.max_change)))"
event_faithfulness(e::Reinitialized) = e.exact ? Faithfulness(Exact) :
    Faithfulness(SameDistribution; caveats = ["$(e.method) at t = $(_fmt(e.t)) drew new noise"])

"""
    HistoryTrimmed(t)

Recorded frames before `t` were dropped to bound memory. The export still recomputes them.
"""
struct HistoryTrimmed <: AbstractProvenanceEvent
    t::Float64
end
event_label(e::HistoryTrimmed) = "frames before t = $(_fmt(e.t)) dropped"
event_faithfulness(::HistoryTrimmed) = Faithfulness(Exact)

"""
    AbstractSource

Origin of an item: `NotebookSource`, `ForkSource`, `MemberSource`.
"""
abstract type AbstractSource end

"""
    NotebookSource(code = "prob")

The run comes from the caller's code; exports expect the problem bound to `code`.
"""
struct NotebookSource <: AbstractSource
    code::String
end
NotebookSource() = NotebookSource("prob")

"""
    Provenance(source, start = nothing, events = [])

Origin, start and event log of a run. `start` is the `RunStart` of live runs and
`nothing` for saved ones. `copy` freezes the log, so later edits of a parent never change what
its forks were made from.
"""
struct Provenance
    source::AbstractSource
    start::Union{Nothing, RunStart}
    events::Vector{AbstractProvenanceEvent}
end
Provenance(source::AbstractSource, start = nothing) = Provenance(source, start, AbstractProvenanceEvent[])
Base.copy(p::Provenance) = Provenance(p.source, p.start, copy(p.events))

"""
    ForkSource(parent, t, parent_provenance, edits; note = "")

Forked from item `parent` at `t` with `edits` applied. `parent_provenance` is the parent's
record frozen at the fork point.
"""
struct ForkSource <: AbstractSource
    parent::Symbol
    t::Float64
    parent_provenance::Provenance
    edits::Vector{AbstractProvenanceEvent}
    note::String
end
ForkSource(parent::Symbol, t::Real, prov::Provenance, edits; note::AbstractString = "") =
    ForkSource(parent, Float64(t), prov, collect(AbstractProvenanceEvent, edits), String(note))

"""
    MemberSource(group, member)

Member number `member` of the item group `group`.
"""
struct MemberSource <: AbstractSource
    group::Symbol
    member::Int
end

"""
    source_label(source) -> String

The source line of an item, such as `"forked from A at t = 3.0 · τ 1.0 → 1.4"`.
"""
source_label(::NotebookSource) = "from code"
source_label(s::MemberSource) = "member #$(s.member) of $(s.group)"
function source_label(s::ForkSource)
    parts = ["forked from $(s.parent) at t = $(_fmt(s.t))"]
    append!(parts, event_label.(s.edits))
    isempty(s.note) || push!(parts, s.note)
    return join(parts, " · ")
end

"""
    log_event!(provenance, event) -> provenance

Append `event`. Repeated edits of one parameter at one time collapse into a single edit (a
dragged slider is one change), and a collapsed edit that changes nothing is dropped.
"""
log_event!(p::Provenance, e::AbstractProvenanceEvent) = (push!(p.events, e); p)
function log_event!(p::Provenance, e::ParameterEdit)
    i = findlast(x -> x isa ParameterEdit && x.t == e.t && x.desc == e.desc, p.events)
    old = i === nothing ? e.old : p.events[i].old
    i === nothing || deleteat!(p.events, i)
    old == e.new || push!(p.events, ParameterEdit(e.t, e.desc, old, e.new))
    return p
end
function log_event!(p::Provenance, e::HistoryTrimmed)
    filter!(x -> !(x isa HistoryTrimmed), p.events)
    push!(p.events, e)
    return p
end
function log_event!(p::Provenance, e::Reinitialized)
    filter!(x -> !(x isa Reinitialized && x.t == e.t && x.method == e.method), p.events)
    push!(p.events, e)
    return p
end

"""
    provenance_faithfulness(p) -> Faithfulness

Combined faithfulness of the event log and, for forks, of the frozen parent record and the
fork edits. A parent that cannot be replayed leaves its fork reproducible from the fork time
on. Problem-type effects (stochastic runs) are added by the fork rules.
"""
function provenance_faithfulness(p::Provenance)
    f = foldl(combine, event_faithfulness.(p.events); init = Faithfulness(Exact))
    s = p.source
    s isa ForkSource || return f
    pf = provenance_faithfulness(s.parent_provenance)
    pf.level === FromTime && (pf = Faithfulness(FromTime; from_t = s.t, pf.caveats))
    return combine(pf, foldl(combine, event_faithfulness.(s.edits); init = f))
end
