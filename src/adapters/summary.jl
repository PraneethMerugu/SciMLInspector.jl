# Scalar summary adapter: runs that reduce to named scalar metrics (nonlinear solves,
# per-run summaries, ensemble reductions). Hides time controls and fills the workspace.

"""
    SummaryRunAdapter(metrics; source = nothing, title = "Summary", retcode = nothing)

Adapter over named scalar metrics, given as a `NamedTuple`, `AbstractDict`, or vector of
`name => value` pairs. Has a single frame, and no time axis, so the
layout shows only the metrics plot. Also constructed by `inspect(::NonlinearSolution)`.
"""
struct SummaryRunAdapter{S} <: AbstractRunAdapter
    source::S
    names::Vector{Symbol}
    values::Vector{Float64}
    title::String
    retcode::Any
    catalog::Vector{SymbolDescriptor}
end

function SummaryRunAdapter(
        metrics::AbstractVector{<:Pair}; source = nothing, title::AbstractString = "Summary", retcode = nothing
    )
    names = Symbol[Symbol(first(m)) for m in metrics]
    vals = Float64[_scalar_float(last(m)) for m in metrics]
    cat = SymbolDescriptor[SymbolDescriptor(n, i, :metric) for (i, n) in enumerate(names)]
    return SummaryRunAdapter(source, names, vals, String(title), retcode, cat)
end
SummaryRunAdapter(nt::NamedTuple; kw...) = SummaryRunAdapter(collect(pairs(nt)); kw...)
SummaryRunAdapter(d::AbstractDict; kw...) = SummaryRunAdapter(sort!(collect(pairs(d)); by = string ∘ first); kw...)

function SummaryRunAdapter(sol::SciMLBase.AbstractNonlinearSolution; title::AbstractString = "Nonlinear solution")
    u = sol.u
    names = attempt(Symbol[], "the names of the unknowns") do
        Symbol[_sym_name(s) for s in _sorted_by_index(sol, SII.variable_symbols(sol), SII.variable_index)]
    end
    metrics = Pair{Symbol, Float64}[]
    if u isa Number
        push!(metrics, :u => Float64(u))
    else
        for (i, v) in enumerate(vec(collect(u)))
            nm = i <= length(names) ? names[i] : Symbol("u[$i]")
            push!(metrics, nm => _scalar_float(v))
        end
    end
    if hasproperty(sol, :resid) && sol.resid !== nothing
        r = sol.resid
        push!(metrics, :residual_norm => sqrt(sum(x -> abs2(Float64(x)), r isa Number ? (r,) : r)))
    end
    return SummaryRunAdapter(metrics; source = sol, title, retcode = sol.retcode)
end

frame_count(::SummaryRunAdapter) = 1
run_times(::SummaryRunAdapter) = [0.0]
time_label(::SummaryRunAdapter) = ""
inspectable_symbols(a::SummaryRunAdapter) = a.catalog
default_series(a::SummaryRunAdapter) = a.catalog
problem_of(a::SummaryRunAdapter) = nothing
stats_of(::SummaryRunAdapter) = nothing
retcode_of(a::SummaryRunAdapter) = a.retcode
algorithm_of(::SummaryRunAdapter) = nothing
is_field(::SummaryRunAdapter) = false

function evaluate_symbol(a::SummaryRunAdapter, d::SymbolDescriptor, i::Integer; entity = nothing)
    return a.values[d.key]
end

time_domain(::SummaryRunAdapter) = NO_TIME_DOMAIN
interpolation_kind(::SummaryRunAdapter) = :none
