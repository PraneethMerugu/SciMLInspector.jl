# Scripts of whole workspaces.

"""
    workspace_code(view_or_state; input = names of the runs) -> String

The `inspect` call that opens the current arrangement for the same input: `"sol"`, `"prob, Tsit5()"` and so
on, or what you pass as `input`. A live run starts over, so its time, forks and edits are not part of the call;
[`export_workspace`](@ref) writes them.
"""
workspace_code(v; kwargs...) = workspace_code(v.state; kwargs...)
function workspace_code(st::SessionState; input::AbstractString = _input_code(st))
    w = workspace_spec(st)
    st.adapter isa IntegratorAdapter && (w = carry_over(w, [run_adapter(first(st.items))]))
    return _inspect_code(st, w, input)
end

_input_code(st::SessionState) = _input_code(st, st.adapter)
_input_code(::SessionState, ::AbstractRunAdapter) = "run"
_input_code(::SessionState, ::EnsembleAdapter) = "ens"
_input_code(::SessionState, ::SummaryRunAdapter) = "metrics"
_input_code(st::SessionState, ::SolutionAdapter) = (ids = [item_id(it) for it in st.items]; length(ids) == 1 ? "sol" : join(("sol_$id" for id in ids), ", "))
_input_code(::SessionState, a::IntegratorAdapter) = (code = _alg_code(a.alg)[2]; code === nothing ? "prob" : "prob, $code")

function _inspect_code(st::SessionState, w::WorkspaceSpec, input::AbstractString)
    kws = ["plots" => _vector_code(w.plots); _workspace_keywords(w)]
    a = st.adapter
    hasproperty(a, :invariants) && !isempty(a.invariants) && pushfirst!(kws, "invariants" => repr(a.invariants))
    if a isa IntegratorAdapter && startswith(input, "prob")
        _, opts, tstops, callback = _options_code(a.init_kwargs)
        tstops === nothing || push!(opts, "tstops = $tstops")
        callback === nothing || push!(opts, "callback = $callback")
        isempty(opts) || pushfirst!(kws, "init_kwargs" => "(; $(join(opts, ", ")))")
    end
    return _call_code("inspect", input, kws)
end

"""
    export_workspace(view_or_state) -> String

A script that computes every run of a view and opens them in the current arrangement. Live runs and their
forks become saved solutions over their whole time span. Ensembles are expected as `ens`.
"""
export_workspace(v) = export_workspace(v.state)
function export_workspace(st::SessionState)
    # `inspect` calls the runs it is given A, B, ...
    ids = Dict(item_id(it) => _run_id(k) for (k, it) in enumerate(st.items) if it isa Union{SolutionItem, LiveBranchItem})
    io, w = IOBuffer(), workspace_spec(st; ids)
    st.adapter isa SummaryRunAdapter && return _summary_workspace(st, w)
    println(io, "# SciMLInspector workspace: ", join((plot_label(typeof(p)) for p in w.plots), ", "))
    if st.adapter isa EnsembleAdapter
        println(io, "# Expects the inspected ensemble bound to `ens`.")
        println(io, "using SciMLInspector\n\n", _inspect_code(st, w, "ens"))
        return String(take!(io))
    end
    probs, body, packages, missing_ = _problem_names(st), IOBuffer(), String["SciMLBase"], String[]
    for it in st.items
        id, a = item_id(it), run_adapter(it)
        f = item_faithfulness(it)
        println(body, "\n# run $(item_label(it)): $(source_label(provenance(it).source)). Reproduces it: $(faith_label(f))")
        foreach(c -> println(body, "#   note: ", c), f.caveats)
        code = IOBuffer()
        if export_solve(code, it, a)
            append!(packages, export_packages(it, a))
            println(body, "sol_$id = let", probs[id] == "prob" ? "" : " prob = $(probs[id])")
            foreach(l -> println(body, isempty(l) ? "" : "    " * l), eachline(IOBuffer(take!(code))))
            println(body, "    sol\nend")
        else
            println(body, "# there is no code for this run")
            push!(missing_, "sol_$id")
        end
    end
    expects = [unique!(sort!([probs[item_id(it)] for it in st.items if !("sol_$(item_id(it))" in missing_)])); missing_]
    println(io, "# Expects ", join(("`$x`" for x in expects), ", "), " as inspected (functions are not serialized).")
    _symbolic_export_root(st.adapter) === nothing || println(io, "# Symbolic maps: also expects the ModelingToolkit system used to build `prob` bound to `sys`.")
    foreach(p -> println(io, "using ", p), unique(packages))
    println(io, "using SciMLInspector")
    write(io, take!(body))
    live = st.adapter isa IntegratorAdapter
    # a saved run opens at its start unless told otherwise
    live && (w = WorkspaceSpec(w; cursor = something(cursor_time(st.cursor[]), current_time(st))))
    println(io, "\n", _inspect_code(st, _by_position(st, w), join(("sol_$(item_id(it))" for it in st.items), ", ")))
    if live
        println(io, "\n# To steer a new live run in this arrangement instead:")
        foreach(l -> println(io, "# ", l), eachline(IOBuffer(workspace_code(st))))
    end
    return String(take!(io))
end

# `inspect(sol_A, sol_C)` names its runs A and B: after a run was removed, the workspace has to follow, and the runs
# keep their old letters as names.
function _by_position(st::SessionState, w::WorkspaceSpec)
    new = Dict(item_id(it) => _run_id(k) for (k, it) in enumerate(st.items))
    all(((a, b),) -> a === b, new) && return w
    moved(s) = (id = s === nothing ? nothing : selection_item(s); id === nothing || new[id] === id ? s : s isa StatePoint ? StatePoint(new[id], s.t) : (r = retarget(s, new[id]); selection_item(r) === new[id] ? r : NoSelection()))
    looks = [ItemSpec(new[item_id(it)]; label = item_label(it) == string(new[item_id(it)]) ? "" : item_label(it), color = ap.color, ap.visible, ap.plots) for it in st.items for ap in (st.appearances[item_id(it)],)]
    active = new[st.active_item[]]
    own = [k => haskey(v, :selection) ? merge(v, (; selection = moved(v.selection))) : v for (k, v) in w.own]
    return WorkspaceSpec(w; items = looks, active = active === _run_id(1) ? nothing : active, own, selection = moved(w.selection))
end

# `prob` for every run of the first run's model function; other models get a name of their own.
function _problem_names(st::SessionState)
    f(it) = (p = problem_of(run_adapter(it)); p !== nothing && hasproperty(p, :f) && hasproperty(p.f, :f) ? SciMLBase.unwrapped_f(p.f.f) : nothing)   # a solve wraps `f` anew
    f1 = f(first(st.items))
    return Dict(item_id(it) => f(it) === f1 ? "prob" : "prob_$(item_id(it))" for it in st.items)
end

function _summary_workspace(st::SessionState, w::WorkspaceSpec)
    io = IOBuffer()
    export_item(io, active_item(st), ExportContext(st; plot = false))
    println(io, "using SciMLInspector\n\n", _inspect_code(st, w, "metrics"))
    return String(take!(io))
end

"""
    script_lowers(script) -> Bool

`true` when every top-level expression of `script` parses and lowers without error.
"""
function script_lowers(script::AbstractString)
    ex = Meta.parseall(String(script))
    m = Module(:SciMLInspectorExportCheck)
    for arg in ex.args
        arg isa LineNumberNode && continue
        arg isa Expr && arg.head === :error && return false
        arg isa Expr && arg.head === :incomplete && return false
        if arg isa Expr && arg.head in (:using, :import)
            continue
        end
        low = Meta.lower(m, arg)
        low isa Expr && low.head in (:error, :incomplete) && return false
    end
    return true
end
