# Typed selections: what the user pointed at, independent of the plot it was clicked in.

"""
    AbstractSelection

What is selected in a workspace. Methods: `selection_item`, `selection_time`,
[`selection_summary`](@ref), [`resolve`](@ref), [`selection_series`](@ref). Domain packages add
subtypes of [`AbstractEntitySelection`](@ref).
"""
abstract type AbstractSelection end

"""
    AbstractEntitySelection <: AbstractSelection

Base type for a domain package's tracked objects (cells, agents, ...), which can move or
disappear; implement [`resolve`](@ref) for them.
"""
abstract type AbstractEntitySelection <: AbstractSelection end

"""
    NoSelection()
"""
struct NoSelection <: AbstractSelection end

"""
    ItemSelection(item)
"""
struct ItemSelection <: AbstractSelection
    item::Symbol
end

"""
    StatePoint(item, t)

The state of `item` at time `t`.
"""
struct StatePoint <: AbstractSelection
    item::Symbol
    t::Float64
end

"""
    SiteSelection(item, site)

Array index `site` (a tuple) of a field-valued state.
"""
struct SiteSelection{N} <: AbstractSelection
    item::Symbol
    site::NTuple{N, Int}
end

"""
    MemberSelection(group, member)
"""
struct MemberSelection <: AbstractSelection
    group::Symbol
    member::Int
end

"""
    ConditionSelection(group, condition)
"""
struct ConditionSelection <: AbstractSelection
    group::Symbol
    condition::Int
end

"""
    MetricSelection(item, name)
"""
struct MetricSelection <: AbstractSelection
    item::Symbol
    name::Symbol
end

"""
    selection_item(selection) -> Union{Nothing, Symbol}

Id of the item (or group) the selection belongs to.
"""
selection_item(s::AbstractSelection) = s.item
selection_item(::NoSelection) = nothing
selection_item(s::Union{MemberSelection, ConditionSelection}) = s.group

"""
    selection_time(selection) -> Union{Nothing, Float64}

The time a selection fixes, or `nothing` when it follows the cursor.
"""
selection_time(::AbstractSelection) = nothing
selection_time(s::StatePoint) = s.t

"""
    Resolution(status, selection)

Result of [`resolve`](@ref): `:present`, `:absent`, or `:moved` with the updated selection.
"""
struct Resolution
    status::Symbol
    selection::AbstractSelection
    function Resolution(status::Symbol, s::AbstractSelection)
        status in (:present, :absent, :moved) || throw(ArgumentError("status must be :present, :absent or :moved; got :$status"))
        return new(status, s)
    end
end
_present_if(ok::Bool, s::AbstractSelection) = Resolution(ok ? :present : :absent, s)

"""
    resolve(selection, adapter, cursor) -> Resolution

Whether the selected thing exists in the run at `cursor`.
"""
resolve(s::AbstractSelection, ::AbstractRunAdapter, ::AbstractCursor) = Resolution(:present, s)
resolve(s::NoSelection, ::AbstractRunAdapter, ::AbstractCursor) = Resolution(:absent, s)
resolve(s::StatePoint, a::AbstractRunAdapter, ::AbstractCursor) = _present_if(frame_at(a, cursor_for(a, s.t)) !== nothing, s)
resolve(s::MemberSelection, a::EnsembleAdapter, ::AbstractCursor) = _present_if(1 <= s.member <= member_count(a), s)
resolve(s::ConditionSelection, a::EnsembleAdapter, ::AbstractCursor) = _present_if(1 <= s.condition <= length(a.conditions), s)
resolve(s::MetricSelection, a::AbstractRunAdapter, ::AbstractCursor) = _present_if(any(d -> d.name === s.name, inspectable_symbols(a)), s)
function resolve(s::SiteSelection, a::AbstractRunAdapter, c::AbstractCursor)
    i = frame_at(a, c)
    return _present_if(i !== nothing && checkbounds(Bool, state_at(a, i), s.site...), s)
end

"""
    selection_summary(selection, adapter, cursor) -> String

One readable line for the selection panel.
"""
selection_summary(s::AbstractSelection, ::AbstractRunAdapter, ::AbstractCursor) = string(s)
site_label(s::SiteSelection) = "site ($(join(s.site, ", ")))"
selection_summary(::NoSelection, ::AbstractRunAdapter, ::AbstractCursor) = "nothing selected"
selection_summary(s::ItemSelection, ::AbstractRunAdapter, ::AbstractCursor) = "item $(s.item)"
function selection_summary(s::StatePoint, a::AbstractRunAdapter, ::AbstractCursor)
    i = frame_at(a, cursor_for(a, s.t))
    i === nothing && return "$(s.item) has no data at $(time_label(a)) = $(_fmt(s.t))"
    vals = ["$(d.label) = $(_fmt(evaluate_symbol(a, d, i)))" for d in state_descriptors(a)]
    return join(["$(s.item) · $(time_label(a)) = $(_fmt(run_times(a)[i]))"; vals], " · ")
end
function selection_summary(s::SiteSelection, a::AbstractRunAdapter, c::AbstractCursor)
    resolve(s, a, c).status === :present || return "$(s.item) · $(site_label(s)) · no data at $(time_label(a)) = $(_fmt(something(cursor_time(c), NaN)))"
    i = frame_at(a, c)
    return "$(s.item) · $(site_label(s)) · $(time_label(a)) = $(_fmt(run_times(a)[i])) · u = $(_fmt(state_at(a, i)[s.site...]))"
end
selection_summary(s::MemberSelection, a::EnsembleAdapter, ::AbstractCursor) =
    "member #$(s.member) · $(a.conditions[a.member_condition[s.member]].label)"
selection_summary(s::ConditionSelection, a::EnsembleAdapter, ::AbstractCursor) =
    "$(a.conditions[s.condition].label) · $(length(a.conditions[s.condition].members)) member(s)"
function selection_summary(s::MetricSelection, a::AbstractRunAdapter, ::AbstractCursor)
    q = quantity(a, s.name)
    return "$(quantity_label(q)) = $(_fmt(quantity_value(q, a, 1)))"
end

"""
    selection_series(selection, adapter) -> Union{Nothing, (; label, t, y)}

Time series of the selected thing, or `nothing` when it has none. It may also name `gaps`, the rows with
`y = NaN` at which the curve breaks.
"""
selection_series(::AbstractSelection, ::AbstractRunAdapter) = nothing
_site_name(s::SiteSelection, a::AbstractRunAdapter) = (eltype(state_at(a, 1)) <: Complex ? "Re " : "") * "u[$(join(s.site, ", "))]"
function selection_series(s::SiteSelection, a::AbstractRunAdapter)
    n = frame_count(a)
    (n >= 1 && checkbounds(Bool, state_at(a, 1), s.site...)) || return nothing
    return (; label = _site_name(s, a), t = Float64.(run_times(a)), y = Float64[_scalar_float(state_at(a, i)[s.site...]) for i in 1:n])
end

# A pulse or another edit of the state breaks the curve.
function selection_series(s::SiteSelection, a::IntegratorAdapter)
    (frame_count(a) >= 1 && checkbounds(Bool, state_at(a, 1), s.site...)) || return nothing
    at(u) = _scalar_float(u[s.site...])
    c = _join_steps(a, [[Float64[at(u) for u in st.us] for st in a.steps]], [Float64[at(u) for u in a.us]])
    return (; label = _site_name(s, a), c.t, y = c.cols[1], c.gaps)
end

"""
    selection_diagnostics(selection, adapter, cursor) -> Vector{DiagnosticItem}

Diagnostics of the selected thing, listed after those of the run. Default: none; for an ensemble those of
the selected member.
"""
selection_diagnostics(::AbstractSelection, ::AbstractRunAdapter, ::AbstractCursor) = DiagnosticItem[]
function selection_diagnostics(s::Union{MemberSelection, ConditionSelection}, a::EnsembleAdapter, c::AbstractCursor)
    i = selected_member(s, a)
    i === nothing && return DiagnosticItem[]
    m = a.members[i]
    return DiagnosticItem[DiagnosticItem(it.level, "#$i " * it.label, it.message) for it in sciml_diagnostics(m, a.summary ? 1 : nearest_frame(m, c))]
end

"""
    retarget(selection, item) -> AbstractSelection

The same thing in another run, when that makes sense: a site stays the same site after steering
another item, while a state at a time belongs to the run it was picked from.
"""
retarget(s::AbstractSelection, ::Symbol) = s
retarget(s::SiteSelection, item::Symbol) = SiteSelection(item, s.site)
