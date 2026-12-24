# Provenance and exported code of runs that were solved again.

"""
    ResolvedSource(parent, edits, options, assumed)

The run of item `parent` solved again from its start with `edits` and the solver keywords `options`,
which were not given by the caller when `assumed`.
"""
struct ResolvedSource <: AbstractSource
    parent::Symbol
    edits::Vector{AbstractProvenanceEvent}
    options::NamedTuple
    assumed::Bool
end
source_label(s::ResolvedSource) = isempty(s.edits) ? "same as $(s.parent)" : join(["$(s.parent) solved again"; event_label.(s.edits)], " · ")

"""
    resolved_item(id, outcome; label = string(id)) -> SolutionItem

The new run of a `ResolveOutcome` as an item, with its source.
"""
function resolved_item(id::Symbol, o::ResolveOutcome; label::AbstractString = string(id))
    o.adapter === nothing && throw(ArgumentError("there is no run: $(o.message)"))
    # without edits it is the original run, with caches of its own
    a = isempty(o.plan.edits) ? _fresh_adapter(o.adapter) : o.adapter
    return SolutionItem(id, a; label, source = ResolvedSource(o.plan.parent, o.plan.edits, o.plan.options, o.plan.assumed))
end

# `(; edits, options)` when it is known how to compute the run of a saved item, else `nothing`.
function _recipe(it::SolutionItem, a::SolutionAdapter)
    s = provenance(it).source
    s isa ResolvedSource && return (; s.edits, s.options)
    baseline_faithfulness(a) === nothing && return nothing
    return (; edits = AbstractProvenanceEvent[], options = _solve_options(a))
end

item_faithfulness(it::SolutionItem) = _item_faithfulness(it, it.adapter)
_item_faithfulness(it::SolutionItem, a) = combine(provenance_faithfulness(it.provenance), run_faithfulness(a))
function _item_faithfulness(it::SolutionItem, a::SolutionAdapter)
    r = _recipe(it, a)
    r === nothing && return combine(provenance_faithfulness(it.provenance), run_faithfulness(a))
    src = it.provenance.source
    (src isa ResolvedSource && !isempty(src.edits)) || return something(baseline_faithfulness(a), run_faithfulness(a))
    f = _recipe_faithfulness(a, r.options)
    src.assumed && return combine(f, Faithfulness(AssumedOptions; caveats = [ASSUMED_OPTIONS]))
    doubt = _options_doubt(a)
    return doubt === nothing ? f : combine(f, Faithfulness(Unverified; caveats = ["with the given options, $doubt"]))
end

function _recipe_faithfulness(a::SolutionAdapter, options::NamedTuple)
    a.resolving.solver === nothing || return Faithfulness(
        _is_random(a.prob) ? SameDistribution : Exact; caveats = ["expects the function given as `resolve` bound to `resolve`"]
    )
    return combine(_named_options_faithfulness(options), _solver_faithfulness(last(_solver_code(a))))
end

# `(packages, code, note)` of the solver. The solution of a delay problem names only the inner method.
function _solver_code(a::SolutionAdapter)
    alg = algorithm_of(a)
    pkgs, code, note = _alg_code(alg)
    if _is_dde(a.prob) && _inner_method(alg) === nothing
        return unique([_solver_package("DelayDiffEq"); pkgs]), "MethodOfSteps($(something(code, "")))", note
    end
    return pkgs, code, note
end

# `(packages, keywords, comments)` for a `solve` call, with what is saved.
function _solve_keywords(a::SolutionAdapter, options::NamedTuple)
    pkgs, kws, tstops, callback = _options_code(options)
    tstops === nothing || push!(kws, "tstops = $tstops")
    callback === nothing || push!(kws, "callback = $callback")
    comments = String[]
    for k in (:adaptive, :saveat, :save_idxs, :dense, :save_everystep, :save_on, :save_start, :save_end, :seed)
        k in _SAVING_OPTIONS && get(options, k, nothing) !== nothing || continue
        # the rest of the script numbers the states as the problem does
        if k === :save_idxs && !a.field
            push!(comments, "# the run saved only the states $(repr(_index_numbers(a, options[k]))) (`save_idxs`): this saves all of them")
            continue
        end
        v = k === :save_idxs ? _index_numbers(a, options[k]) : options[k]
        pc = v isa AbstractRange ? (nothing, repr(v)) : _option_code(v)
        pc === nothing ? push!(comments, "# `$k` of the original call is not written out: only what is saved differs") : push!(kws, "$k = $(k === :seed ? repr(v) : pc[2])")
    end
    return pkgs, kws, comments
end
_index_numbers(a, v) = v
_index_numbers(a, v::Integer) = v
_index_numbers(a, v::AbstractVector{<:Integer}) = v
_index_numbers(a, v::AbstractVector) =
    attempt(() -> Int[SII.variable_index(_inner_problem(a.prob), x) for x in v], v, "the numbers of the saved states")

function export_packages(it::SolutionItem, a::SolutionAdapter)
    r = _recipe(it, a)
    r === nothing && return invoke(export_packages, Tuple{AbstractItem, SolutionAdapter}, it, a)
    a.resolving.solver === nothing || return String[]
    return [_solver_code(a)[1]; _solve_keywords(a, r.options)[1]]
end

function export_solve(io::IO, it::SolutionItem, a::SolutionAdapter)
    r = _recipe(it, a)
    r === nothing && return invoke(export_solve, Tuple{IO, AbstractItem, SolutionAdapter}, io, it, a)
    edits = _edits_code(io, a, r.edits)
    println(io, "prob_export = ", isempty(edits) ? "prob" : "remake(prob; $(join(edits, ", ")))")
    if a.resolving.solver !== nothing
        println(io, "sol = resolve(prob_export)  # the function given to `inspect`")
        return true
    end
    _, kws, comments = _solve_keywords(a, r.options)
    foreach(c -> println(io, c), comments)
    # callbacks and jumps may change what they are given: the solve gets its own copy
    println(io, "sol = ", _solve_call("deepcopy(prob_export)", _solver_code(a)[2], kws))
    return true
end

# Keywords of the `remake` call for the edits, after the lines that prepare them.
function _edits_code(io::IO, a::SolutionAdapter, edits)
    root = _symbolic_export_root(a)
    name(ref) = root === nothing ? repr(_sym_name(ref)) : symbol_code(root, ref)
    ps = ParameterEdit[e for e in edits if e isa ParameterEdit]
    us = StateEdit[e for e in edits if e isa StateEdit]
    kws = String[]
    P = _root(a).prob isa SciMLBase.AbstractJumpProblem ? "prob.prob" : "prob"
    if !isempty(ps)
        mode, p = ps[1].desc.key.mode, _inner_problem(a.prob).p
        if mode === :index
            _items_code(io, "p_patch", "$P.p", p, _inner_problem(_root(a).prob).p, [e.desc.key.ref => e.new for e in ps])
            push!(kws, "p = p_patch")
        else
            push!(
                kws, "p = " * (
                    mode === :sii ? "[" * join(["$(name(e.desc.key.ref)) => $(_lit(e.new))" for e in ps], ", ") * "]" :
                        mode === :field ? "merge($P.p, (; " * join(["$(e.desc.key.ref) = $(_lit(e.new))" for e in ps], ", ") * "))" : _lit(ps[1].new)
                )
            )
        end
    end
    if !isempty(us)
        old = _inner_problem(_root(a).prob).u0
        descs = [_edited_symbol(e, _root(a), resolve_symbols(a)) for e in us]
        if any(d -> !(d.key isa Integer), descs)
            push!(kws, "u0 = [" * join(["$(name(d.key)) => $(_lit(only(e.new)))" for (d, e) in zip(descs, us)], ", ") * "]")
        elseif old isa Number
            push!(kws, "u0 = $(_lit(only(us[1].new)))")
        else
            from = _model_state(old) === old ? "$P.u0" : "$P.u0.u"
            _items_code(io, "u0_patch", from, _model_state(_inner_problem(a.prob).u0), _model_state(old), [only(e.indices) => only(e.new) for e in us])
            push!(kws, "u0 = u0_patch")
        end
    end
    return kws
end

# Lines that define `var` as `from` with some entries changed. `x` is the edited container, `old` the original.
function _items_code(io::IO, var, from, x, old, entries)
    if x isa AbstractArray && (ismutable(x) || _has_items(x))
        println(io, "$var = ", eltype(x) !== eltype(old) ? "float($from)" : "copy($from)")
        foreach(((k, v),) -> println(io, "$var[$k] = $(_lit(v))"), entries)
    else
        println(io, "$var = ", foldl((c, (k, v)) -> "Base.setindex($c, $(_lit(v)), $k)", entries; init = from))
    end
    return nothing
end
