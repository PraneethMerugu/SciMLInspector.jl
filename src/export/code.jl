# Trait 5: copy-ready Julia scripts and parameter patches (validated with `Meta.lower`).
#
# A live item is exported by walking its provenance: every ancestor is solved up to the fork
# time, forks start from the end of their parent, and edits made while steering are replayed by a
# `DiscreteCallback` at the times they were made.

_lit(x::Bool) = x ? "true" : "false"
_lit(x::Integer) = string(x)
_lit(x::AbstractFloat) = isfinite(x) ? repr(Float64(x)) : (isnan(x) ? "NaN" : (x > 0 ? "Inf" : "-Inf"))
_lit(x::Real) = repr(Float64(x))
_lit(x::AbstractVector{<:Real}) = "[" * join(_lit.(x), ", ") * "]"
function _lit(x::AbstractMatrix{<:Real})
    rows = [join(_lit.(x[i, :]), " ") for i in axes(x, 1)]
    return "[" * join(rows, "; ") * "]"
end
_lit(x) = repr(x)

const MAX_LITERAL_ELEMENTS = 400

_is_ident(s::Symbol) = Base.isidentifier(s) && !(s in (:end, :begin, :function, :let, :for, :if, :while))

_param_entries(::AbstractRunAdapter) = Tuple{SymbolDescriptor, Any}[]
function _param_entries(a::Union{SolutionAdapter, IntegratorAdapter}, p = parameters_of(a))
    descs = filter(d -> d.kind === :parameter, inspectable_symbols(a))
    target = index_provider(a)
    out = Tuple{SymbolDescriptor, Any}[]
    for d in descs
        v = param_value(target, p, d.key)
        v isa Real && push!(out, (d, v))
    end
    return out
end

# The patch lists what can be steered: fixed (`tunable = false`) parameters are left out.
function export_parameter_patch(st::SessionState)
    a = st.adapter
    a isa EnsembleAdapter && return _format_patch(_ensemble_param_entries(a, _ensemble_member(st)))
    ents = _param_entries(a)
    root = _symbolic_export_root(a)
    if root !== nothing
        # a symbolic map is what `remake(prob; p = p_patch)` accepts for ModelingToolkit problems
        maps = ["$(symbol_code(root, d.key.ref)) => $(_lit(v))" for (d, v) in ents if d.tunable]
        return "[" * join(maps, ", ") * "]  # needs the system bound to `sys`"
    end
    # index-mode patches are the whole parameter vector, so they keep every entry
    all(e -> e[1].key.mode === :index, ents) && return _format_patch(ents)
    return _format_patch(filter(e -> e[1].tunable, ents))
end

function _format_patch(ents)
    isempty(ents) && return "(;)"
    if all(e -> e[1].key.mode === :index, ents)
        return _lit(Float64[Float64(v) for (_, v) in ents])
    end
    good = [(d, v) for (d, v) in ents if _is_ident(d.name)]
    skipped = [(d, v) for (d, v) in ents if !_is_ident(d.name)]
    s = isempty(good) ? "(;)" : "(; " * join(["$(d.name) = $(_lit(v))" for (d, v) in good], ", ") * ")"
    if !isempty(skipped)
        s *= "  # not representable as NamedTuple keys (set with SymbolicIndexingInterface.setp): " *
            join(["$(d.name) = $(_lit(v))" for (d, v) in skipped], ", ")
    end
    return s
end

# Root symbolic system when every state and parameter can be referenced as code (e.g.
# `sys.α` for ModelingToolkit models), else `nothing`.
function _symbolic_export_root(a::AbstractRunAdapter)
    root = adapter_root(a)
    root === nothing && return nothing
    descs = filter(d -> d.kind in (:state, :parameter), inspectable_symbols(a))
    isempty(descs) && return nothing
    for d in descs
        key = d.kind === :parameter ? d.key.ref : d.key
        (d.kind === :parameter && d.key.mode !== :sii) && return nothing
        c = symbol_code(root, key)
        c === nothing && return nothing
    end
    return root
end

# The problem that holds the state, in code.
_problem_code(prob) = prob isa SciMLBase.AbstractJumpProblem ? "prob.prob" : "prob"

function _u0_code(a::AbstractRunAdapter, u)
    _has_jumps(u) && return nothing      # with thresholds of jumps, which are drawn at the start
    states = filter(d -> d.kind === :state, inspectable_symbols(a))
    root = _symbolic_export_root(a)
    if root !== nothing && u isa AbstractVector
        parts = String[]
        for d in states
            i = state_component_index(a, d)
            i === nothing && return nothing
            push!(parts, "$(symbol_code(root, d.key)) => $(_lit(u[i]))")
        end
        return "[" * join(parts, ", ") * "]"
    end
    if !isempty(states) && all(d -> !(d.key isa Integer) && _is_ident(d.name), states) && u isa AbstractVector
        parts = String[]
        for d in states
            i = state_component_index(a, d)
            i === nothing && return nothing
            push!(parts, ":$(d.name) => $(_lit(u[i]))")
        end
        return "[" * join(parts, ", ") * "]"
    end
    u isa Real && return _lit(u)
    u isa AbstractArray{<:Real} || return nothing
    length(u) > MAX_LITERAL_ELEMENTS && return nothing
    # the model may need the type of a static array, a partition and the like
    if !(u isa Array) && ndims(u) == 1
        P = _problem_code(a.prob)
        return ismutable(u) || _has_items(u) ? "copyto!(copy($P.u0), $(_lit(collect(u))))" : "convert(typeof($P.u0), $(_lit(collect(u))))"
    end
    ndims(u) <= 2 && return _lit(u)
    return "reshape($(_lit(vec(u))), $(join(size(u), ", ")))"
end

# `(definition, keyword)` that set the parameters `p` in a `remake` call; `var` names the patch.
function _p_remake_code(a::AbstractRunAdapter, p = parameters_of(a); var::AbstractString = "p_patch")
    ents = _param_entries(a, p)
    isempty(ents) && return nothing, nothing
    root = _symbolic_export_root(a)
    if root !== nothing
        maps = ["$(symbol_code(root, d.key.ref)) => $(_lit(v))" for (d, v) in ents]
        return "$var = [" * join(maps, ", ") * "]", "p = $var"
    end
    modes = unique([e[1].key.mode for e in ents])
    patch = _format_patch(ents)
    if modes == [:sii]
        return "$var = $patch", "p = [k => v for (k, v) in pairs($var)]"
    elseif modes == [:field]
        return "$var = $patch", "p = merge(prob.p, $var)"
    elseif modes == [:index]
        # the model may need the type of a tuple, a static or a labeled vector
        P = "$(_problem_code(a.prob)).p"
        kept = p isa Tuple ? "Tuple($patch)" : p isa Array ? patch : ismutable(p) || _has_items(p) ? "copyto!(copy($P), $patch)" : "convert(typeof($P), $patch)"
        return "$var = $kept", "p = $var"
    elseif modes == [:scalar]
        return "$var = $(_lit(ents[1][2]))", "p = $var"
    end
    return "$var = $patch", nothing
end

const _REDUCE_CODE = Dict(
    :mean => "[sum(u) / length(u) for u in sol.u]", :min => "minimum.(sol.u)",
    :max => "maximum.(sol.u)", :norm => "[sqrt(sum(abs2, u)) for u in sol.u]",
)

function _series_code(d::SymbolDescriptor)
    d.kind === :independent && return "sol.t"
    d.kind === :parameter && return nothing
    if d.kind === :expr
        binds = any(q -> q.kind === :field, d.key.used) ? nothing : _expr_binding_lines(d.key)
        return binds === nothing ? nothing : "[let; $(join([binds; d.key.source], "; ")); end for i in eachindex(sol.t)]"
    end
    if d.key isa Tuple && length(d.key) == 2 && d.key[1] === :reduce
        return get(_REDUCE_CODE, d.key[2], nothing)
    end
    if d.key isa Integer
        return "getindex.(sol.u, $(d.key))"
    end
    _is_ident(d.name) && return "sol[:$(d.name)]"
    return nothing
end

# `edits` are the parameter edits made after the start: an expression that reads an edited parameter
# must use the value that held at `sol.t[i]`.
function _expr_binding_lines(c::CompiledExpr, edits = ParameterEdit[])
    lines = String[]
    bound_u = false
    bound_p = false
    for d in c.used
        if d.kind === :independent
            push!(lines, "$(d.name) = sol.t[i]")
        elseif (d.kind === :state || d.kind === :element) && d.key isa Integer
            bound_u || push!(lines, "u = sol.u[i]")
            bound_u = true
        elseif d.kind in (:state, :observed) && _is_ident(d.name)
            push!(lines, "$(d.name) = sol[:$(d.name)][i]")
        elseif d.kind === :derived && haskey(_REDUCE_CODE, d.key isa Tuple ? d.key[2] : nothing)
            push!(lines, "$(d.name) = $(_REDUCE_CODE[d.key[2]])[i]")
        elseif d.kind === :parameter
            k = d.key
            if k.mode === :sii && _is_ident(d.name)
                push!(lines, "$(d.name) = prob_export.ps[:$(d.name)]")
            elseif k.mode === :field
                push!(lines, "$(d.name) = prob_export.p.$(d.name)")
            elseif k.mode === :index
                bound_p || push!(lines, isempty(edits) ? "p = prob_export.p" : "p = collect(prob_export.p)")
                bound_p = true
            elseif k.mode === :scalar
                push!(lines, "p = prob_export.p")
            else
                return nothing
            end
        else
            return nothing
        end
    end
    for e in edits
        any(==(e.desc), c.used) || continue
        k = e.desc.key
        target = k.mode === :index ? "p[$(k.ref)]" : k.mode === :scalar ? "p" : string(e.desc.name)
        push!(lines, "sol.t[i] >= $(_lit(e.t)) && ($target = $(_lit(e.new)))")
    end
    return lines
end

function _plot_lines!(io, spec::AbstractPlotSpec, a::AbstractRunAdapter)
    println(io)
    println(io, "# --- figure (any Makie backend; CairoMakie for static PNG/SVG) ---")
    println(io, "using CairoMakie")
    println(io, "fig = Figure(; size = (760, 560))")
    export_plot(io, spec, a)
    println(io, "save(\"sciml_inspector_export.png\", fig)")
    return nothing
end

"""
    export_plot(io, spec, adapter)

Print Makie code that draws `spec` into `fig` from the exported names `sol` and `i_cursor`. The fallback
draws the default time series.
"""
function export_plot(io::IO, ::AbstractPlotSpec, a::AbstractRunAdapter)
    return export_plot(io, TimeseriesSpec(), a)
end

function export_plot(io::IO, spec::PhaseSpec, a::AbstractRunAdapter)
    P = spec.idxs === nothing ? _default_projection(a) : [resolve_idx(a, i) for i in spec.idxs]
    codes = [_series_code(d) for d in P]
    any(isnothing, codes) && return export_plot(io, TimeseriesSpec(), a)
    if length(P) == 3
        println(io, "ax = Axis3(fig[1, 1]; xlabel = $(repr(P[1].label)), ylabel = $(repr(P[2].label)), zlabel = $(repr(P[3].label)))")
        println(io, "lines!(ax, $(codes[1]), $(codes[2]), $(codes[3]); color = sol.t)")
        println(io, "scatter!(ax, [$(codes[1])[i_cursor]], [$(codes[2])[i_cursor]], [$(codes[3])[i_cursor]]; color = :orange, markersize = 14)")
    else
        println(io, "ax = Axis(fig[1, 1]; xlabel = $(repr(P[1].label)), ylabel = $(repr(P[2].label)))")
        println(io, "lines!(ax, $(codes[1]), $(codes[2]); color = sol.t)")
        println(io, "scatter!(ax, [$(codes[1])[i_cursor]], [$(codes[2])[i_cursor]]; color = :orange, markersize = 14)")
    end
    return nothing
end

function export_plot(io::IO, ::StepSizeSpec, a::AbstractRunAdapter)
    println(io, "ax = Axis(fig[1, 1]; xlabel = $(repr(time_label(a))), ylabel = \"step size\", yscale = log10)")
    println(io, "steps = unique(sol.t)")
    println(io, "scatterlines!(ax, steps[2:end], abs.(diff(steps)); markersize = 5)")
    println(io, "vlines!(ax, [sol.t[i_cursor]]; color = :orange, linestyle = :dash)")
    return nothing
end

function export_plot(io::IO, ::KymographSpec, ::AbstractRunAdapter)
    println(io, "ax = Axis(fig[1, 1])")
    println(io, "hm = heatmap!(ax, sol.t, 1:length(sol.u[1]), permutedims(reduce(hcat, sol.u)))")
    println(io, "vlines!(ax, [sol.t[i_cursor]]; color = :orange, linestyle = :dash)")
    println(io, "Colorbar(fig[1, 2], hm)")
    return nothing
end

function export_plot(io::IO, spec::FieldSliceSpec, a::AbstractRunAdapter)
    u = state_at(a, 1)
    println(io, "ax = Axis(fig[1, 1])")
    if ndims(u) >= 3
        k = spec.index == 0 ? cld(size(u, spec.axis), 2) : spec.index
        println(io, "hm = heatmap!(ax, selectdim(sol.u[i_cursor], $(spec.axis), $k))")
    else
        println(io, "hm = heatmap!(ax, sol.u[i_cursor])")
    end
    println(io, "Colorbar(fig[1, 2], hm)")
    return nothing
end

function export_plot(io::IO, spec::TimeseriesSpec, a::AbstractRunAdapter)
    println(io, "ax = Axis(fig[1, 1]; xlabel = $(repr(time_label(a))))")
    for d in resolve_series(a, spec.idxs)
        code = _series_code(d)
        code === nothing && continue
        println(io, "lines!(ax, sol.t, $code; label = $(repr(d.label)))")
    end
    println(io, "vlines!(ax, [sol.t[i_cursor]]; color = :orange, linestyle = :dash)")
    println(io, "axislegend(ax)")
    return nothing
end

"""
    ExportContext(state; plot = true, spec = nothing)

What an item exporter may use: the session (time cursor, expression), whether to add plotting code, and
the spec of the plot to draw. Without `spec` it is the plot whose settings are open.
"""
struct ExportContext
    state::SessionState
    plot::Bool
    spec::Union{Nothing, AbstractPlotSpec}
end
function ExportContext(st::SessionState; plot::Bool = true, spec::Union{Nothing, AbstractPlotSpec} = nothing)
    k = st.selected_plot[]
    spec === nothing && checkbounds(Bool, st.plots, k) && (spec = plot_spec(st.plots[k]))
    return ExportContext(st, plot, spec)
end

# The spec to draw for a run: the context's when it can show the run (a pinned member cannot be drawn as
# a parameter map), otherwise the run's own main plot.
function _export_spec(ctx::ExportContext, a::AbstractRunAdapter)
    s = ctx.spec
    s !== nothing && typeof(s) in plot_kinds(a) && plot_availability(typeof(s), a).ok && return s
    return first(default_workspace(a).plots)
end

function export_item(st::SessionState, id::Symbol = st.active_item[]; kwargs...)
    io = IOBuffer()
    export_item(io, find_item(st, id), ExportContext(st; kwargs...))
    return String(take!(io))
end

export_item(io::IO, it::AbstractItem, ctx::ExportContext) = _export_run(io, it, run_adapter(it), ctx)
# A run type with a method of `export_solve` needs nothing else for a whole script.
function _export_run(io::IO, it::AbstractItem, a::AbstractRunAdapter, ctx::ExportContext)
    code = IOBuffer()
    export_solve(code, it, a) ||
        return println(io, "# item $(item_label(it)): no exporter for $(nameof(typeof(a))); define `export_solve(io, item, adapter)`")
    _print_header(io, it, a, item_faithfulness(it), export_packages(it, a))
    write(io, take!(code))
    _export_view(io, a, current_time(ctx.state), ctx)
    return nothing
end

function _print_header(io::IO, it::AbstractItem, a::AbstractRunAdapter, f::Faithfulness, packages)
    println(io, "# SciMLInspector export: item $(item_label(it)) ($(source_label(provenance(it).source)))")
    println(io, "# Reproduces the inspected run: $(faith_label(f))")
    foreach(c -> println(io, "#   note: ", c), f.caveats)
    println(io, "# Expects the inspected problem bound to `prob` (functions are not serialized).")
    _symbolic_export_root(a) === nothing ||
        println(io, "# Symbolic maps: also expects the ModelingToolkit system used to build `prob` bound to `sys`.")
    println(io, "using SciMLBase")
    foreach(p -> println(io, "using ", p), filter(!=("SciMLBase"), unique(packages)))
    println(io)
    return nothing
end

# `extra` keywords go after the literal ones; `prob_export` and `sol` are the names later code uses.
_solve_call(prob::AbstractString, algcode, kws; f = "solve") =
    "$f(" * join([prob; algcode === nothing ? String[] : [algcode]], ", ") * (isempty(kws) ? "" : "; " * join(kws, ", ")) * ")"

# Time cursor, derived expression and figure, shared by saved and live runs.
function _export_view(io::IO, a::AbstractRunAdapter, tc::Real, ctx::ExportContext, edits = ParameterEdit[])
    st = ctx.state
    println(io, "t_cursor = $(_lit(tc))")
    println(io, "i_cursor = argmin(abs.(sol.t .- t_cursor))")
    println(io, "u_cursor = sol.u[i_cursor]")
    c = st.compiled_expr
    if c !== nothing
        binds = _expr_binding_lines(c, edits)
        if binds === nothing || any(d -> d.kind === :field, c.used)
            println(io, "# derived expression (not exportable as scalar code): ", c.source)
        else
            println(io, "derived = map(eachindex(sol.t)) do i")
            foreach(l -> println(io, "    ", l), binds)
            println(io, "    ", c.source)
            println(io, "end  # ", c.source)
        end
    end
    ctx.plot && _plot_lines!(io, _export_spec(ctx, a), a)
    return nothing
end
