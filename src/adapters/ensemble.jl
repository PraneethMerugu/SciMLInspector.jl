# Ensemble / parameter-sweep adapter: one member adapter per trajectory (or per scalar
# summary), swept axes detected from member parameters and initial states, members grouped
# into conditions, and member series resampled onto one common time grid.

"""
    SweepAxis(name, label, values, source)

One swept quantity of an ensemble: `values[i]` for member `i`. `source` is `:parameter` or
`:initial` (an initial-state component that differs between members), or `:start` when the states are arrays:
then the values are the numbers of the different start states.
"""
struct SweepAxis
    name::Symbol
    label::String
    values::Vector{Float64}
    source::Symbol
end

"""
    ConditionGroup(id, label, values, members)

Members sharing identical swept values (replicates of one condition).
"""
struct ConditionGroup
    id::Int
    label::String
    values::Vector{Float64}   # one entry per swept axis
    members::Vector{Int}
end

const ENSEMBLE_GRID_POINTS = 201

"""
    EnsembleAdapter(members; source = nothing, probs = nothing, notes = String[])

Adapter over an ensemble. `members` are [`SolutionAdapter`](@ref)s (trajectory ensembles)
or [`SummaryRunAdapter`](@ref)s (ensembles whose `output_func` reduced each run to scalars).
Built by `inspect(::EnsembleSolution)`, `inspect(probs, ens)`, `inspect(::EnsembleProblem,
ens)`, and `inspect(::Vector{<:ODESolution})`.

Sweep axes are the parameters (and initial-state components) whose values differ between
members; members with identical swept values form one `ConditionGroup`. Parameters are read from
`probs` where given. A solution holds its parameters as they are at the end of the run, so without `probs`
the notes warn when callbacks may have changed them. Start states that are arrays are numbered.

Trajectory members are compared on a common time grid: the members' own saved times when all members
share them, otherwise $(ENSEMBLE_GRID_POINTS) evenly spaced points (reported in the diagnostics). Between
its saved times a member has the values of its own interpolant, the last value when it is a map or a jump
process, and otherwise linearly interpolated ones.

The adapter is immutable input data shared by all sessions; the selected and pinned members live
in `SessionState`.
"""
mutable struct EnsembleAdapter <: AbstractRunAdapter
    source::Any
    members::Vector{AbstractRunAdapter}
    probs::Vector{Any}
    ok::Vector{Bool}
    catalog::Vector{SymbolDescriptor}
    axes::Vector{SweepAxis}
    conditions::Vector{ConditionGroup}
    member_condition::Vector{Int}
    times::Vector{Float64}
    shared_grid::Bool
    summary::Bool
    field::Bool
    notes::Vector{String}
    invariants::Vector{String}
    cache::Dict{Any, Matrix{Float64}}
    lock::ReentrantLock
end

_member_ok(a::SolutionAdapter) = SciMLBase.successful_retcode(a.sol.retcode)
function _member_ok(a::SummaryRunAdapter)
    rc = a.retcode
    rc === nothing && return all(isfinite, a.values)
    return SciMLBase.successful_retcode(rc)
end
_member_ok(::AbstractRunAdapter) = true

function _member_problem(a::SolutionAdapter)
    return a.prob
end
_member_problem(::AbstractRunAdapter) = nothing

function EnsembleAdapter(
        members::AbstractVector{<:AbstractRunAdapter};
        source = nothing, probs = nothing, notes = String[], invariants = String[]
    )
    n = length(members)
    n >= 1 || throw(ArgumentError("EnsembleAdapter: the ensemble has no members"))
    mem = AbstractRunAdapter[m for m in members]
    summary = all(m -> m isa SummaryRunAdapter, mem)
    summary || all(m -> m isa SolutionAdapter, mem) ||
        throw(ArgumentError("EnsembleAdapter: members must be all trajectories or all scalar summaries"))
    pr = probs === nothing ? Any[_member_problem(m) for m in mem] : Any[p for p in probs]
    length(pr) == n || throw(ArgumentError("EnsembleAdapter: got $(length(pr)) problems for $n members"))
    ok = Bool[_member_ok(m) for m in mem]
    catalog = _ensemble_catalog(mem, pr)
    axes = _sweep_axes(mem, pr, catalog)
    conds, mc = _group_conditions(axes, n)
    field = !summary && any(is_field, mem)
    times, shared = summary ? (Float64[0.0], true) : _common_grid(mem)
    nts = String[string(s) for s in notes]
    shared || summary || push!(nts, "members saved at different times: compared at $(length(times)) evenly spaced times, $(_between_saved(mem))")
    summary || _keeps_parameters(mem, pr, catalog) ||
        push!(nts, "members have callbacks: parameters are those at the end of each run, which a callback may have changed. Pass `probs`, the problems before they were solved")
    return EnsembleAdapter(
        source, mem, pr, ok, catalog, axes, conds, mc, times, shared, summary, field, nts,
        String[string(s) for s in invariants], Dict{Any, Matrix{Float64}}(), ReentrantLock()
    )
end

# How the values between the saved times of the members come about, for the notes.
function _between_saved(mem)
    how = (:dense => "interpolated by the solver's interpolant", :previous => "holding the last saved value", :linear => "linearly interpolated")
    kinds = unique(is_field(m) && interpolation_kind(m) === :dense ? :linear : interpolation_kind(m) for m in mem)
    return join([text for (k, text) in how if k in kinds], " or ")
end

# Whether the parameters shown for the members are those they started with, as far as is known. A callback changes
# the parameters that the solution holds.
_keeps_parameters(mem, probs, catalog) = !any(d -> d.kind === :parameter, catalog) || !any(zip(mem, probs)) do (m, prob)
    p = parameters_of(m)
    !isbits(p) && (prob === nothing || _problem_p(prob) === p) && _had_events(m)
end

# Catalog: the first member's symbols. For summary members with problems, the problems'
# parameters are appended so sweeps over them are detected.
function _ensemble_catalog(mem, probs)
    cat = copy(inspectable_symbols(mem[1]))
    if mem[1] isa SummaryRunAdapter && probs[1] !== nothing
        p = _problem_p(probs[1])
        for d in _parameter_descriptors(probs[1], p)
            any(c -> c.name === d.name, cat) || push!(cat, d)
        end
    end
    return cat
end

# The problem counts before the solution, whose parameters a callback may have changed.
function _member_param(m::AbstractRunAdapter, prob, d::SymbolDescriptor)
    v = prob === nothing ? nothing : attempt(() -> param_value(prob, _problem_p(prob), d.key), nothing, "$(d.label) of a member")
    if v === nothing && m isa SolutionAdapter
        v = attempt(() -> evaluate_symbol(m, d, 1), nothing, "$(d.label) of a member")
    end
    return _scalar_float(v)
end

function _varies(v::Vector{Float64})
    fin = filter(isfinite, v)
    length(fin) == length(v) || return false
    return any(x -> !isapprox(x, fin[1]; rtol = 1.0e-12, atol = 0.0), fin)
end

function _sweep_axes(mem, probs, catalog)
    axes = SweepAxis[]
    n = length(mem)
    for d in catalog
        d.kind === :parameter || continue
        vals = Float64[_member_param(mem[i], probs[i], d) for i in 1:n]
        _varies(vals) && push!(axes, SweepAxis(d.name, d.label, vals, :parameter))
    end
    if mem[1] isa SolutionAdapter && !is_field(mem[1])
        for d in catalog
            d.kind === :state || continue
            vals = Float64[_scalar_float(evaluate_symbol(mem[i], d, 1)) for i in 1:n]
            _varies(vals) && push!(axes, SweepAxis(Symbol(d.name, "₀"), "$(d.label)(t₀)", vals, :initial))
        end
    end
    if any(is_field, mem)
        starts = _numbered_starts(mem)
        _varies(starts) && push!(axes, SweepAxis(:u₀, "start state", starts, :start))
    end
    # drop axes that duplicate another axis exactly (e.g. symmetric couplings)
    out = SweepAxis[]
    for ax in axes
        any(o -> o.values == ax.values, out) || push!(out, ax)
    end
    return out
end

# Start states that are arrays, numbered in the order in which they first appear.
function _numbered_starts(mem)
    seen, out = Any[], Float64[]
    for m in mem
        u = state_at(m, 1)
        k = findfirst(v -> isequal(u, v), seen)
        k === nothing && (push!(seen, u); k = length(seen))
        push!(out, k)
    end
    return out
end

_round_key(x::Float64) = isfinite(x) ? round(x; sigdigits = 12) : x

_axis_text(ax::SweepAxis, i::Int) = ax.source === :start ? "$(ax.label) #$(Int(ax.values[i]))" : "$(ax.label)=$(_fmt(ax.values[i]))"

function _group_conditions(axes::Vector{SweepAxis}, n::Int)
    conds = ConditionGroup[]
    index = Dict{Vector{Float64}, Int}()
    mc = Vector{Int}(undef, n)
    for i in 1:n
        key = Float64[_round_key(ax.values[i]) for ax in axes]
        cid = get(index, key, 0)
        if cid == 0
            cid = length(conds) + 1
            index[key] = cid
            lbl = isempty(axes) ? "all members" : join([_axis_text(ax, i) for ax in axes], ", ")
            push!(conds, ConditionGroup(cid, lbl, Float64[ax.values[i] for ax in axes], Int[i]))
        else
            push!(conds[cid].members, i)
        end
        mc[i] = cid
    end
    return conds, mc
end

function _common_grid(mem)
    ts = [Float64.(run_times(m)) for m in mem]
    all(t -> t == ts[1], ts) && return ts[1], true
    lo, hi = minimum(minimum, ts), maximum(maximum, ts)
    hi > lo || return Float64[lo], true
    grid = collect(range(lo, hi; length = ENSEMBLE_GRID_POINTS))
    return all(t -> last(t) < first(t), ts) ? reverse!(grid) : grid, false      # runs backwards in time
end

# --- trait methods -----------------------------------------------------------------------

frame_count(a::EnsembleAdapter) = length(a.times)
run_times(a::EnsembleAdapter) = a.times
time_label(a::EnsembleAdapter) = a.summary ? "" : time_label(a.members[1])
inspectable_symbols(a::EnsembleAdapter) = a.catalog
is_field(a::EnsembleAdapter) = a.field
problem_of(a::EnsembleAdapter) = a.probs[1]
retcode_of(a::EnsembleAdapter) = all(a.ok) ? SciMLBase.ReturnCode.Success : SciMLBase.ReturnCode.Failure
member_count(a::EnsembleAdapter) = length(a.members)
time_domain(a::EnsembleAdapter) = a.summary ? NO_TIME_DOMAIN : TimeDomain(eltype(run_times(a.members[1])) <: Integer ? :step : :time, a.times[1], a.times[end], time_label(a))
# Members are compared on the common grid, where only grid values are known.
function interpolation_kind(a::EnsembleAdapter)
    a.summary && return :none
    return a.shared_grid && all(m -> interpolation_kind(m) === :previous, a.members) ? :previous : :linear
end

function default_series(a::EnsembleAdapter)
    return filter(d -> d.kind in (:state, :observed, :derived, :metric), default_series(a.members[1]))
end

"""
    member_value_matrix(adapter, desc) -> Matrix{Float64}

`desc` for every member (rows) on the common time grid (columns). Cached per symbol.
"""
function member_value_matrix(a::EnsembleAdapter, d::SymbolDescriptor)
    return lock(a.lock) do
        get!(a.cache, (:sym, d)) do
            _resample_members(a, d, m -> symbol_series(m, d))
        end
    end
end

"""
    member_expr_matrix(adapter, cexpr) -> Matrix{Float64}

Scalar SafeExpr evaluated for every member on the common time grid. Non-scalar results
throw a `SafeExprError`.
"""
function member_expr_matrix(a::EnsembleAdapter, c::CompiledExpr)
    return lock(a.lock) do
        get!(() -> _resample_members(a, _expr_descriptor(c), m -> _expr_at_frames(m, c)), a.cache, (:expr, c.source))
    end
end
_expr_descriptor(c::CompiledExpr) = SymbolDescriptor(Symbol(c.source), c, :expr)
_expr_at_frames(m::AbstractRunAdapter, c::CompiledExpr) = Float64[_scalar_expr(evaluate_expr(m, c, i), c) for i in 1:frame_count(m)]

# `saved(m)` gives the values of `d` at the saved times of a member.
function _resample_members(a::EnsembleAdapter, d::SymbolDescriptor, saved)
    G = length(a.times)
    M = fill(NaN, length(a.members), G)
    for (i, m) in enumerate(a.members)
        M[i, :] .= a.shared_grid ? view(saved(m), 1:G) : _values_between(m, d, saved(m), a.times)
    end
    return M
end

# The values of `d` in a member at the times `grid`, NaN outside its run. `ys` are those at its saved times, which count
# where `grid` has the same time.
function _values_between(m::AbstractRunAdapter, d::SymbolDescriptor, ys::Vector{Float64}, grid::Vector{Float64})
    ts = Float64.(run_times(m))
    out = _interp_linear(ts, ys, grid)
    kind = interpolation_kind(m)
    kind in (:dense, :previous) || return out
    saved = Set(ts)
    at = [k for (k, t) in enumerate(grid) if min(ts[1], ts[end]) <= t <= max(ts[1], ts[end]) && !(t in saved)]
    isempty(at) && return out
    v = d.kind === :expr ? _expr_between(m, d.key, grid[at], kind) : _symbol_between(m, d, grid[at], kind)
    v === nothing || (out[at] = v)
    return out
end

function _symbol_between(m::AbstractRunAdapter, d::SymbolDescriptor, ts::Vector{Float64}, kind::Symbol)
    d.kind === :independent && return ts
    kind === :dense && return dense_values(m, d, ts)
    ys, saved = symbol_series(m, d), Float64.(run_times(m))
    back = saved[end] < saved[1]
    return [ys[searchsortedlast(saved, t; rev = back)] for t in ts]
end

function _expr_between(m::AbstractRunAdapter, c::CompiledExpr, ts::Vector{Float64}, kind::Symbol)
    state_at(m, 1) isa Union{Complex, AbstractArray{<:Complex}} && return nothing      # its columns are only the real part
    moving = last(_read_by(m, c))
    all(d -> d.kind in (:independent, :state, :observed, :derived), moving) || return nothing
    cols = [_symbol_between(m, d, ts, kind) for d in moving]
    return any(isnothing, cols) ? nothing : _expr_rows(m, c, (; t = ts, cols, gaps = Int[]), moving)
end

function _interp_linear(ts::Vector{Float64}, ys::Vector{Float64}, grid::Vector{Float64})
    out = fill(NaN, length(grid))
    isempty(ts) && return out
    ts[end] < ts[1] && return _interp_linear(-ts, ys, -grid)
    for (k, t) in enumerate(grid)
        (t < ts[1] || t > ts[end]) && continue
        j = searchsortedlast(ts, t)
        if j >= length(ts)
            out[k] = ys[end]
        elseif ts[j] == t || ts[j + 1] == ts[j]
            out[k] = ys[j]
        else
            w = (t - ts[j]) / (ts[j + 1] - ts[j])
            out[k] = (1 - w) * ys[j] + w * ys[j + 1]
        end
    end
    return out
end

# Ensemble-level symbol values: one entry per member at grid frame `i`.
function evaluate_symbol(a::EnsembleAdapter, d::SymbolDescriptor, i::Integer; entity = nothing)
    d.kind === :independent && return a.times[i]
    if a.summary
        return Float64[_scalar_float(_summary_value(a, k, d)) for k in eachindex(a.members)]
    end
    d.kind === :parameter && return Float64[_member_param(a.members[k], a.probs[k], d) for k in eachindex(a.members)]
    d.kind in (:field, :element) && return Float64[NaN for _ in a.members]
    return member_value_matrix(a, d)[:, i]
end

function _summary_value(a::EnsembleAdapter, k::Int, d::SymbolDescriptor)
    m = a.members[k]
    d.kind === :parameter && return _member_param(m, a.probs[k], d)
    j = findfirst(==(d.name), m.names)
    return j === nothing ? NaN : m.values[j]
end

# `symbol_series` of the ensemble is the across-member mean (NaN-skipping).
function symbol_series(a::EnsembleAdapter, d::SymbolDescriptor)
    a.summary && return Float64[_nanmean(evaluate_symbol(a, d, 1))]
    d.kind === :independent && return copy(a.times)
    M = member_value_matrix(a, d)
    return Float64[_nanmean(view(M, :, j)) for j in axes(M, 2)]
end

function evaluate_expr(a::EnsembleAdapter, c::CompiledExpr, frame::Integer)
    a.summary && return eval_compiled(c, d -> evaluate_symbol(a, d, 1))
    return member_expr_matrix(a, c)[:, frame]
end

# NaN marks missing samples (e.g. a failed member's grid past its failure time) and is
# skipped; ±Inf is a real value and propagates, so a diverging member is never hidden.
function _nanmean(v)
    s, k = 0.0, 0
    for x in v
        isnan(x) && continue
        s += x
        k += 1
    end
    return k == 0 ? NaN : s / k
end

function _nanstd(v)
    m = _nanmean(v)
    isfinite(m) || return NaN
    s, k = 0.0, 0
    for x in v
        isnan(x) && continue
        s += (x - m)^2
        k += 1
    end
    return k <= 1 ? NaN : sqrt(s / (k - 1))      # one value has no spread
end

# Mean and standard deviation over the rows `members` of a member matrix, only where all of them have a value: when
# a member ends before the others, the mean of the rest would jump. A member without any value is left out.
# `whole` tells whether there was no such time.
function _group_curve(M::AbstractMatrix{Float64}, members)
    rows = [k for k in members if !all(isnan, view(M, k, :))]
    here = [count(k -> !isnan(M[k, j]), rows) for j in axes(M, 2)]
    full(j) = here[j] == length(rows)
    mean = Float64[full(j) ? _nanmean(view(M, rows, j)) : NaN for j in axes(M, 2)]
    std = Float64[full(j) ? _nanstd(view(M, rows, j)) : NaN for j in axes(M, 2)]
    return (; mean, std, n = length(rows), whole = all(j -> here[j] == 0 || full(j), axes(M, 2)))
end

"""
    member_metric(adapter, metric, reduce, frame) -> Vector{Float64}

Per-member scalar. `metric` is a `SymbolDescriptor`, a `CompiledExpr`, or `:retcode_ok`.
`reduce` is `:cursor` (value at grid `frame`), `:final` (each member's last saved value),
`:max`, `:min` (over each member's own saved values), or `:mean` (over the common grid, whose
times are evenly spaced where those of the solver are not).
"""
function member_metric(a::EnsembleAdapter, metric, reduce::Symbol, frame::Integer)
    n = length(a.members)
    metric === :retcode_ok && return Float64[ok ? 1.0 : 0.0 for ok in a.ok]
    if a.summary
        if metric isa CompiledExpr
            return Float64[_scalar_float(eval_compiled(metric, d -> _summary_value(a, k, d))) for k in 1:n]
        end
        return Float64[_scalar_float(_summary_value(a, k, metric)) for k in 1:n]
    end
    if metric isa SymbolDescriptor && metric.kind === :parameter
        return evaluate_symbol(a, metric, 1)
    end
    if reduce === :final
        if metric isa CompiledExpr
            return Float64[_scalar_expr(evaluate_expr(m, metric, frame_count(m)), metric) for m in a.members]
        end
        return Float64[_scalar_float(evaluate_symbol(m, metric, frame_count(m))) for m in a.members]
    end
    reduce in (:max, :min) && return _member_extremes(a, metric)[:, reduce === :min ? 1 : 2]
    M = metric isa CompiledExpr ? member_expr_matrix(a, metric) : member_value_matrix(a, metric)
    reduce === :cursor && return M[:, clamp(frame, 1, size(M, 2))]
    return Float64[_nanmean(view(M, k, :)) for k in 1:n]
end

# Smallest and largest saved value of every member, kept like the values on the grid.
function _member_extremes(a::EnsembleAdapter, metric)
    values_of(m) = metric isa CompiledExpr ? _expr_at_frames(m, metric) : symbol_series(m, metric)
    return lock(a.lock) do
        get!(a.cache, (:extremes, metric isa CompiledExpr ? metric.source : metric)) do
            out = Matrix{Float64}(undef, length(a.members), 2)
            for (k, m) in enumerate(a.members)
                ys = values_of(m)
                out[k, 1], out[k, 2] = _nanmin(ys), _nanmax(ys)
            end
            out
        end
    end
end

function _scalar_expr(v, c::CompiledExpr)
    v isa Real && return Float64(v)
    throw(SafeExprError("Ensemble metrics need a scalar expression; `$(c.source)` gives $(typeof(v))"))
end

_nanmax(v) = (f = filter(!isnan, v); isempty(f) ? NaN : maximum(f))
_nanmin(v) = (f = filter(!isnan, v); isempty(f) ? NaN : minimum(f))

"""
    metric_candidates(adapter) -> Vector{SymbolDescriptor}

Scalar symbols usable as ensemble metrics.
"""
function metric_candidates(a::EnsembleAdapter)
    return filter(d -> d.kind in (:state, :observed, :derived, :metric), a.catalog)
end

function Base.show(io::IO, a::EnsembleAdapter)
    return print(
        io, "EnsembleAdapter(", length(a.members), " members, ", length(a.conditions), " conditions, ",
        a.summary ? "summary" : "$(length(a.times)) grid points", ")"
    )
end

# --- constructors from SciML ensemble objects ---------------------------------------------

_summary_metrics(x::NamedTuple) = collect(pairs(x))
_summary_metrics(x::AbstractDict) = sort!(collect(pairs(x)); by = string ∘ first)
_summary_metrics(x::AbstractVector{<:Pair}) = x
_summary_metrics(x::Real) = [:value => x]
_summary_metrics(x::AbstractVector{<:Real}) = [Symbol("u[$i]") => v for (i, v) in enumerate(x)]
_summary_metrics(x::Tuple{Vararg{Real}}) = [Symbol("u[$i]") => v for (i, v) in enumerate(x)]
_summary_metrics(x) = throw(ArgumentError("cannot interpret ensemble member output of type $(typeof(x)) as scalar metrics"))

"""
    member_adapter(x; invariants) -> AbstractRunAdapter

Adapter for one ensemble member output.
"""
member_adapter(sol::SciMLBase.AbstractTimeseriesSolution; invariants = String[]) = SolutionAdapter(sol; invariants)
member_adapter(sol::SciMLBase.AbstractNonlinearSolution; kw...) = SummaryRunAdapter(sol)
member_adapter(x; kw...) = SummaryRunAdapter(_summary_metrics(x); title = "Member")

# With the problem the ensemble was solved from, the parameters are those `prob_func` gives. It is called again only where
# the members do not tell: when they are reduced to numbers, or when callbacks may have changed their parameters.
function ensemble_adapter(ep::SciMLBase.EnsembleProblem, ens; probs = nothing, invariants = String[])
    probs === nothing || return ensemble_adapter(ens; probs, invariants)
    a = ensemble_adapter(ens; invariants)
    a.summary || !_keeps_parameters(a.members, a.probs, a.catalog) || return a
    probs = _reconstruct_probs(ep, length(a.members))
    if probs === nothing
        a.summary || return a
        note = "prob_func gives other values every time it is called, so the members' parameters are unknown: pass `probs`, the problems that were solved"
    else
        note = "member parameters reconstructed by calling prob_func again for every member"
    end
    return ensemble_adapter(ens; probs, invariants, notes = [note])
end

function ensemble_adapter(ens; probs = nothing, invariants = String[], notes = String[])
    us = ens isa SciMLBase.AbstractEnsembleSolution ? ens.u : ens
    mem = AbstractRunAdapter[member_adapter(x; invariants) for x in us]
    return EnsembleAdapter(mem; source = ens, probs, notes, invariants)
end

# Reconstruct member problems from an `EnsembleProblem` (needed when `output_func` reduced
# members to scalars, so the solutions no longer carry their problems). Calls
# `prob_func(prob, ctx)` (SciMLBase 3 contract) with `sim_id = i`, `repeat = 1`, and no RNG; failures
# yield `nothing`. Every member is made twice: a `prob_func` that draws random values gives two different
# problems, neither of them the one that was solved, and then the result is `nothing`.
function _reconstruct_probs(ep::SciMLBase.EnsembleProblem, n::Integer)
    make(i) = try
        ep.prob_func(deepcopy(ep.prob), SciMLBase.EnsembleContext(i, 1, 1, nothing, nothing, nothing))
    catch e
        e isa InterruptException && rethrow()
        nothing
    end
    rng = copy(default_rng())
    try
        out, again = Any[make(i) for i in 1:n], Any[make(i) for i in 1:n]
        return all(((x, y),) -> _same_problem(x, y), zip(out, again)) ? out : nothing
    finally
        copy!(default_rng(), rng)      # the caller's random numbers go on as if nothing was called
    end
end

_same_problem(x, y) = (x === nothing) == (y === nothing) &&
    all(f -> !(hasproperty(x, f) && hasproperty(y, f)) || _same_p(getproperty(x, f), getproperty(y, f)), (:p, :u0, :tspan))
