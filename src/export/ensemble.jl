# Scripts of ensembles.

# The member an ensemble export describes: the selected one.
_ensemble_member(st::SessionState) = something(selected_member(st.selection[], st.adapter), 1)

function _ensemble_param_entries(a::EnsembleAdapter, i::Integer)
    out = Tuple{SymbolDescriptor, Any}[]
    for d in a.catalog
        d.kind === :parameter || continue
        v = _member_param(a.members[i], a.probs[i], d)
        isfinite(v) && push!(out, (d, v))
    end
    return out
end

function _sweep_table(a::EnsembleAdapter)
    isempty(a.axes) && return "conditions = [(;)]  # replicate ensemble: no swept quantities"
    names = [ax.name for ax in a.axes]
    rows = String[]
    for cg in a.conditions
        if all(_is_ident, names)
            push!(rows, "(; " * join(["$(n) = $(_lit(v))" for (n, v) in zip(names, cg.values)], ", ") * ")")
        else
            push!(rows, "Dict(" * join(["Symbol($(repr(String(n)))) => $(_lit(v))" for (n, v) in zip(names, cg.values)], ", ") * ")")
        end
    end
    return "conditions = [\n" * join(["    " * r for r in rows], ",\n") * ",\n]"
end

# Whether the script of member `i` starts from `prob.u0` although the members start from different states.
function _start_is_lost(a::EnsembleAdapter, i::Integer)
    m = a.members[i]
    m isa SolutionAdapter && m.prob !== nothing || return false
    _saved_from_start(m) && _u0_code(m, first(m.sol.u)) !== nothing && return false
    start(x) = x isa SolutionAdapter && x.prob !== nothing ? _problem_u0(_inner_problem(x.prob)) : nothing
    return !all(x -> isequal(start(x), start(m)), a.members)
end
const START_LOST = Faithfulness(NotReproducible; caveats = ["the members start from different states, and that of this member is too large to write or was not saved: with the ensemble's base problem as `prob`, the script starts from another state"])

function export_item(io::IO, it::EnsembleItemGroup, ctx::ExportContext)
    a = it.adapter
    i = _ensemble_member(ctx.state)
    println(io, "# SciMLInspector export (ensemble: $(member_count(a)) members, $(length(a.conditions)) conditions)")
    println(io, "# selected member: #$i · condition: $(_cond_label(a, i))")
    println(io, "# sweep axes: ", isempty(a.axes) ? "none" : join([ax.label for ax in a.axes], ", "))
    println(io, _sweep_table(a))
    println(io)
    m = a.members[i]
    if m isa SummaryRunAdapter
        good = [(n, v) for (n, v) in zip(m.names, m.values) if _is_ident(n)]
        println(io, "metrics_A = (; ", join(["$n = $(_lit(v))" for (n, v) in good], ", "), ")")
        println(io, "p_patch_A = ", _format_patch(_ensemble_param_entries(a, i)))
        return nothing
    end
    # reproduce member A with the single-run exporter (member problems carry their own p/u0)
    st = ctx.state
    mst = SessionState(m; theme = st.theme[].name)
    try
        if st.compiled_expr !== nothing
            attempt(() -> apply_expression!(mst, st.compiled_expr.source), nothing, "the expression for one member")
        end
        body = export_item(mst; plot = ctx.plot)
        expects = "# Expects the ensemble's base problem bound to `prob`"
        if _start_is_lost(a, i)
            expects = "# Expects the problem of member #$i bound to `prob`"
            body = replace(body, r"# Reproduces the inspected run: .*" => "# Reproduces the inspected run: $(faith_label(START_LOST))\n#   note: $(only(START_LOST.caveats))")
        end
        println(io, replace(body, "# Expects the inspected problem bound to `prob`" => expects))
    finally
        close_state!(mst)
    end
    return nothing
end
