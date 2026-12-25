# Items: the runs of a session. An item names a run (an adapter), where it came from, and how
# it is drawn. Groups hold items lazily, so large ensembles do not create one item per member.

"""
    AbstractItem

One run of a session. Methods: `item_id`, `item_label`, [`run_adapter`](@ref),
`provenance`, and optionally `is_steerable` and `item_faithfulness`. The
defaults read the fields `id`, `label`, `adapter` and `provenance`.
"""
abstract type AbstractItem end

"""
    item_id(item) -> Symbol
"""
item_id(it::AbstractItem) = it.id
"""
    item_label(item) -> String
"""
item_label(it::AbstractItem) = it.label
"""
    run_adapter(item) -> AbstractRunAdapter

The run of an item.
"""
run_adapter(it::AbstractItem) = it.adapter
"""
    provenance(item) -> Provenance

Where the run of an item came from and what was done to it.
"""
provenance(it::AbstractItem) = it.provenance

"""
    is_steerable(item) -> Bool

`true` for live items that a [`LiveController`](@ref) can advance.
"""
is_steerable(::AbstractItem) = false

"""
    item_faithfulness(item) -> Faithfulness

How closely the exported code of `item` reproduces it. The default combines the provenance
with [`run_faithfulness`](@ref) of the adapter.
"""
item_faithfulness(it::AbstractItem) = combine(provenance_faithfulness(provenance(it)), run_faithfulness(run_adapter(it)))

"""
    run_faithfulness(adapter) -> Faithfulness

What is known about reproducing a saved run from its problem alone.
"""
run_faithfulness(::AbstractRunAdapter) = Faithfulness(NotReproducible; caveats = ["no exporter for this run type"])
run_faithfulness(::SummaryRunAdapter) = Faithfulness(NotReproducible; caveats = ["only the metric values are exported"])
function run_faithfulness(a::SolutionAdapter)
    a.prob === nothing && return Faithfulness(NotReproducible; caveats = ["the solution carries no problem"])
    _lost_jumps(a) && return Faithfulness(NotReproducible; caveats = ["the solution does not hold the jumps: open it with `inspect(jump_prob, sol)`"])
    f = Faithfulness(Unverified; caveats = [UNSTORED_OPTIONS])
    _is_random(a.prob) || return f
    _solution_seed(a.sol) === nothing || return f
    return combine(f, Faithfulness(SameDistribution; caveats = ["no seed was recorded"]))
end
function run_faithfulness(a::EnsembleAdapter)
    a.summary && return Faithfulness(NotReproducible; caveats = ["only the metric values are exported"])
    f = foldl(combine, run_faithfulness.(a.members))
    return any(i -> _start_is_lost(a, i), eachindex(a.members)) ? combine(f, START_LOST) : f
end

const UNSTORED_OPTIONS = "a solution does not store its solver options and callbacks: defaults are assumed, and parameters are those at the end of the run"

"""
    is_random(problem) -> Bool | missing

Whether solving `problem` draws random numbers. Known for the problems of SciMLBase. For a problem type of another
package it is `missing` until that package adds a method, and a run is then not called *Exact*.
"""
is_random(prob) = prob === nothing || parentmodule(typeof(prob)) === SciMLBase ? false : missing
is_random(::Union{SciMLBase.AbstractRODEProblem, SciMLBase.AbstractJumpProblem, SciMLBase.AbstractSDDEProblem}) = true
_is_random(prob) = is_random(prob) === true

# The seed a stochastic solve recorded, or `nothing` (0 means "not recorded").
function _solution_seed(sol)
    hasproperty(sol, :seed) || return nothing
    s = sol.seed
    return s isa Integer && !iszero(s) ? UInt64(s) : nothing
end

"""
    SolutionItem(id, adapter; label = string(id), source = NotebookSource())

A saved run: any adapter that cannot be steered.
"""
struct SolutionItem <: AbstractItem
    id::Symbol
    label::String
    adapter::AbstractRunAdapter
    provenance::Provenance
end
SolutionItem(id::Symbol, a::AbstractRunAdapter; label::AbstractString = string(id), source::AbstractSource = NotebookSource()) =
    SolutionItem(id, String(label), a, Provenance(source))

"""
    LiveBranchItem(id, adapter::IntegratorAdapter; source = NotebookSource())

A steerable run: an integrator with its recorded history, plus the log of everything done to
it. Item `A` is the original run; [`fork!`](@ref) adds `B`, `C`, ... Each has its own `checkpoint`, a
[`ForkPoint`](@ref). The first one is its start, which also stays in `origin`.
"""
mutable struct LiveBranchItem <: AbstractItem
    const id::Symbol
    label::String           # `rename_item!`
    const adapter::IntegratorAdapter
    provenance::Provenance  # replaced on rewind and restart, otherwise appended to
    checkpoint::Any         # a `ForkPoint`, which is defined after the items
    const origin::Any       # likewise
    doubts::Vector{String}  # why a script may not repeat it, apart from its log and its options
    function LiveBranchItem(id::Symbol, label::String, a::IntegratorAdapter, prov::Provenance)
        start = fork_point(a; id, provenance = prov)
        unknown = isempty(a.unknown_options) ? String[] : [
                "options of the integrator could not be read" * (a.unknown_options == [:other] ? "" : ": " * join(a.unknown_options, ", ")),
            ]
        _holds_parameters(a.integ) && push!(unknown, "a callback holds the parameters of the problem itself, and a script gives the problem new ones")
        a.prob === nothing || _tells_events(a.integ) || a.integ.t == _inner_problem(a.prob).tspan[1] || push!(unknown, _untold_event(a.integ.t))
        return new(id, label, a, prov, start, start, unknown)
    end
end
LiveBranchItem(id::Symbol, a::IntegratorAdapter; label::AbstractString = string(id), source::AbstractSource = NotebookSource()) =
    LiveBranchItem(id, String(label), a, Provenance(source, run_start(a)))
is_steerable(::LiveBranchItem) = true

"""
    run_start(adapter) -> RunStart

The integrator's current state as the start of a run.
"""
run_start(a::IntegratorAdapter; seed = something(_solution_seed(_integ_sol(a.integ)), Some(_given_seed(a)))) =
    RunStart(Float64(a.integ.t), _copy_state(a.integ.u), deepcopy(a.integ.p), seed, _run_options(a), _event_mark(a.integ))
# some solvers do not store the seed they were given
_given_seed(a::IntegratorAdapter) = (s = get(a.init_kwargs, :seed, nothing); s isa Integer && !iszero(s) ? UInt64(s) : nothing)

# The keywords the run was created with, with the tolerances or the fixed step in any case.
_run_options(a::IntegratorAdapter) = merge(_step_options(a.integ), a.init_kwargs)

function item_faithfulness(it::LiveBranchItem)
    a, prov = it.adapter, it.provenance
    f = combine(provenance_faithfulness(prov), options_faithfulness(a, prov.start.options))
    isempty(it.doubts) || (f = combine(f, Faithfulness(Unverified; caveats = it.doubts)))
    s = prov.start
    prov.source isa ForkSource && !_solves_from_beginning(a, prov) && _records_start(a) && _u0_code(a, s.u) === nothing &&
        (f = combine(f, Faithfulness(Unverified; caveats = ["the start of the fork is too large to write down: a script takes the end of the parent, which can differ from it by an event or by its noise"])))
    f.level === FromTime && _is_dde(a.prob) &&
        (f = combine(f, Faithfulness(NotReproducible; caveats = ["the delay history before t = $(_fmt(f.from_t)) cannot be exported"])))
    ismissing(is_random(a.prob)) && return combine(f, Faithfulness(Unverified; caveats = ["it is not known whether the model draws random numbers: its package can say so with `SciMLInspector.is_random`"]))
    _is_random(a.prob) || return f
    prov.start.seed === nothing && return combine(f, Faithfulness(SameDistribution; caveats = ["no seed was recorded"]))
    prov.source isa ForkSource && return combine(f, _UNVERIFIED_NOISE)
    any(e -> e isa Union{ParameterEdit, StateEdit}, prov.events) && return combine(f, _UNVERIFIED_NOISE)
    return f
end
const _UNVERIFIED_NOISE = Faithfulness(SameDistribution; caveats = ["replaying the noise of an edited or forked run is not verified"])

"""
    default_item(adapter) -> AbstractItem

The item a session starts with.
"""
default_item(a::AbstractRunAdapter) = SolutionItem(:A, a)
default_item(a::IntegratorAdapter) = LiveBranchItem(:A, a)
default_item(a::EnsembleAdapter) = EnsembleItemGroup(:ens, a)

"""
    item_source_line(item) -> String

Source and, for live items, the latest edits: `"from code · b 1.0 → 0.5 at t = 3.2"`.
"""
item_source_line(it::AbstractItem) = source_label(provenance(it).source)
function item_source_line(it::LiveBranchItem)
    prov = it.provenance
    evs = filter(e -> !(e isa HistoryTrimmed), prov.events)
    # a fork's own start is already in its source label
    shown = ["$(event_label(e)) at t = $(_fmt(event_time(e)))" for e in evs[max(1, end - 2):end]]
    length(evs) > 3 && pushfirst!(shown, "$(length(evs) - 3) earlier change(s)")
    return join([source_label(prov.source); shown], " · ")
end

"""
    provenance_diagnostics(item) -> Vector{DiagnosticItem}

What the event log says about the numbers on screen: re-solved states and dropped frames.
"""
provenance_diagnostics(::AbstractItem) = DiagnosticItem[]
function provenance_diagnostics(it::LiveBranchItem)
    out = DiagnosticItem[]
    for e in it.provenance.events
        e isa Reinitialized && push!(out, DiagnosticItem(:info, "reinit", "$(event_label(e)) at t = $(_fmt(e.t))"))
        e isa HistoryTrimmed && push!(out, DiagnosticItem(:info, "history", event_label(e)))
    end
    return out[max(1, end - 3):end]
end

"""
    MemberItem(group_id, member, adapter; label)

One member of an item group, created on demand by `child`.
"""
struct MemberItem <: AbstractItem
    id::Symbol
    label::String
    adapter::AbstractRunAdapter
    provenance::Provenance
end
MemberItem(group::Symbol, member::Integer, a::AbstractRunAdapter; label::AbstractString = "#$member") =
    MemberItem(Symbol(group, "-", member), String(label), a, Provenance(MemberSource(group, Int(member))))

"""
    PinnedItem(item)

A copy of `item` kept in the item list independently of its group.
"""
struct PinnedItem <: AbstractItem
    item::AbstractItem
end
item_id(it::PinnedItem) = Symbol("pin-", last(split(String(item_id(it.item)), '-')))
item_label(it::PinnedItem) = item_label(it.item)
run_adapter(it::PinnedItem) = run_adapter(it.item)
provenance(it::PinnedItem) = provenance(it.item)
item_faithfulness(it::PinnedItem) = item_faithfulness(it.item)

"""
    AbstractItemGroup <: AbstractItem

An item with children: `child_count`, `child` (built on demand) and
`group_aggregate`.
"""
abstract type AbstractItemGroup <: AbstractItem end

"""
    child_count(group) -> Int
"""
function child_count end

"""
    child(group, k) -> AbstractItem

The `k`-th child, created on demand.
"""
function child end

"""
    group_aggregate(group, desc) -> (; t, mean, std)

Mean and sample standard deviation of scalar `desc` over the successful members of the group,
on the ensemble's common time grid. Missing samples (NaN) are skipped.
"""
function group_aggregate end

"""
    EnsembleItemGroup(id, adapter; label = "Ensemble")

An ensemble; its children are its conditions (`ConditionItemGroup`).
"""
struct EnsembleItemGroup <: AbstractItemGroup
    id::Symbol
    label::String
    adapter::EnsembleAdapter
    provenance::Provenance
end
EnsembleItemGroup(id::Symbol, a::EnsembleAdapter; label::AbstractString = "Ensemble", source::AbstractSource = NotebookSource("ens")) =
    EnsembleItemGroup(id, String(label), a, Provenance(source))

"""
    ConditionItemGroup(parent::EnsembleItemGroup, k)

Condition `k` of an ensemble; its children are the replicate members (`MemberItem`).
"""
struct ConditionItemGroup <: AbstractItemGroup
    parent::EnsembleItemGroup
    condition::Int
    function ConditionItemGroup(parent::EnsembleItemGroup, k::Integer)
        checkbounds(parent.adapter.conditions, k)
        return new(parent, Int(k))
    end
end
_condition(g::ConditionItemGroup) = g.parent.adapter.conditions[g.condition]
item_id(g::ConditionItemGroup) = Symbol(item_id(g.parent), "-c", g.condition)
item_label(g::ConditionItemGroup) = _condition(g).label
run_adapter(g::ConditionItemGroup) = g.parent.adapter
provenance(g::ConditionItemGroup) = provenance(g.parent)

_group_members(g::EnsembleItemGroup) = collect(1:member_count(g.adapter))
_group_members(g::ConditionItemGroup) = _condition(g).members

child_count(g::EnsembleItemGroup) = length(g.adapter.conditions)
child_count(g::ConditionItemGroup) = length(_group_members(g))
child(g::EnsembleItemGroup, k::Integer) = ConditionItemGroup(g, k)
function child(g::ConditionItemGroup, k::Integer)
    m = _group_members(g)[k]
    return MemberItem(item_id(g.parent), m, run_adapter(g).members[m])
end

function group_aggregate(g::Union{EnsembleItemGroup, ConditionItemGroup}, d::SymbolDescriptor)
    a = run_adapter(g)
    a.summary && throw(ArgumentError("a summary ensemble has no time series to aggregate"))
    c = _group_curve(member_value_matrix(a, d), filter(i -> a.ok[i], _group_members(g)))
    return (; t = copy(a.times), c.mean, c.std)
end

"""
    ItemAppearance(; color = 1, visible = true, plots = nothing)

How an item is drawn. `color` is a slot of the theme's series palette (it follows theme
switches) or a fixed `"#rrggbb"` string; `plots` lists the plot slots that show the item
(`nothing` for all).
"""
struct ItemAppearance
    color::Union{Int, String}
    visible::Bool
    plots::Union{Nothing, Vector{Int}}
end
function ItemAppearance(; color::Union{Integer, AbstractString} = 1, visible::Bool = true, plots = nothing)
    c = color isa Integer ? Int(color) : (_hex_rgb(color); String(color))
    c isa Int && c < 1 && throw(ArgumentError("color slot must be positive, got $c"))
    return ItemAppearance(c, visible, plots === nothing ? nothing : collect(Int, plots))
end

with_visibility(ap::ItemAppearance, v::Bool) = ItemAppearance(ap.color, v, ap.plots)

"""
    item_color(appearance, theme) -> String

The `#rrggbb` color of an item under `theme`.
"""
item_color(ap::ItemAppearance, t::InspectorTheme) = ap.color isa Int ? t.series[mod1(ap.color, length(t.series))] : ap.color
