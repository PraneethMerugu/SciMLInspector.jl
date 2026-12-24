# Scripts of saved solutions.

function _export_run(io::IO, it::AbstractItem, a::SolutionAdapter, ctx::ExportContext)
    _print_header(io, it, a, item_faithfulness(it), export_packages(it, a))
    export_solve(io, it, a)
    _export_view(io, a, current_time(ctx.state), ctx)
    return nothing
end

"""
    export_solve(io, item, adapter) -> Bool

Print the code that computes the run of `item` from `prob` and binds it to `sol`. `false` when there is no such
code; [`export_workspace`](@ref) then expects the run itself.

Domain packages add a method for their adapter; [`export_item`](@ref) uses it too. The scripts then read the times
`sol.t`, the states `sol.u` and observed quantities `sol[:name]`. Say with [`run_faithfulness`](@ref) how closely the
code reproduces the run.
"""
export_solve(::IO, ::AbstractItem, ::AbstractRunAdapter) = false

"""
    export_packages(item, adapter) -> Vector{String}

Packages the code of [`export_solve`](@ref) uses, as they appear after `using`.
"""
export_packages(::AbstractItem, ::AbstractRunAdapter) = String[]
export_packages(::AbstractItem, a::SolutionAdapter) = first(_solver_code(a))

_is_leaping(prob) = prob isa SciMLBase.AbstractJumpProblem && hasproperty(prob, :regular_jump) && prob.regular_jump !== nothing

# Whether the first saved state is the whole state at the start of the run, in the order of the problem.
_saved_from_start(a::SolutionAdapter) = !(hasproperty(a.prob, :u0) && a.prob.u0 isa Union{Number, AbstractArray} && hasproperty(a.prob, :tspan)) ||
    (size(first(a.sol.u)) == size(a.prob.u0) && first(a.sol.t) == a.prob.tspan[1] && saved_components(a) === nothing)

function export_solve(io::IO, ::AbstractItem, a::SolutionAdapter)
    a.prob === nothing && return false
    _, algcode, algnote = _solver_code(a)
    pdef, pkw = _p_remake_code(a)
    pdef === nothing || println(io, pdef)
    kws = String[]
    whole = _saved_from_start(a)
    # solvers with a fixed step need it in any case
    dt = _is_adaptive(algorithm_of(a)) ? nothing : get(_inferred_options(a), :dt, nothing)
    if whole
        u0 = _u0_code(a, first(a.sol.u))
        u0 === nothing ? println(io, "# u0: keeping prob.u0 (state too large to inline)") : push!(kws, "u0 = $u0")
    else
        println(io, "# the solution holds only a part of the run (`save_idxs`, `save_start` or `saveat`): this solves from prob.u0 and saves all states")
    end
    push!(kws, "tspan = ($(_lit(Float64(whole ? first(a.sol.t) : a.prob.tspan[1]))), $(_lit(Float64(last(a.sol.t)))))")
    pkw === nothing || push!(kws, pkw)
    println(io, "prob_export = remake(prob; ", join(kws, ", "), ")")
    isempty(algnote) || println(io, "# ", algnote)
    skws = String[]
    sk = _is_leaping(a.prob) ? "# saved after every step: leaping methods cannot interpolate whole numbers to other times" :
        _saveat_code(a.sol; from_start = whole || first(a.sol.t) == a.prob.tspan[1])
    sk === nothing || (startswith(sk, "#") ? println(io, sk) : push!(skws, sk))
    dt === nothing || push!(skws, "dt = $(_lit(dt))")
    # the seed a stochastic solve actually used
    seed = _is_random(a.prob) ? _solution_seed(a.sol) : nothing
    seed === nothing || push!(skws, "seed = $(repr(seed))")
    println(io, "sol = ", _solve_call("prob_export", algcode, skws))
    _is_random(a.prob) && seed === nothing &&
        println(io, "# stochastic problem without a recorded seed: pass the original `seed` to reproduce the noise")
    return true
end
