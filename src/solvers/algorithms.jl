# Solvers: what kind they are, and the call that makes one, for scripts.

_is_adaptive(alg) = attempt(() -> SciMLBase.isadaptive(alg), true, "whether the solver is adaptive")

const _IMPLICIT_NAMES = r"Implicit|Newton|Rosenbrock|Rodas|BDF|Radau|LSODA|^IDA|KenCarp|Exponential|Composite|Default|Auto"

# Whether a solver is made for stiff problems, or switches to one that is. Only the names tell.
function _is_implicit(alg)
    alg === nothing && return false
    # a delay problem is solved by a method around the solver
    _inner_method(alg) === nothing || return _is_implicit(_inner_method(alg))
    T = typeof(alg)
    while T !== Any
        occursin(_IMPLICIT_NAMES, string(nameof(T))) && return true
        T = supertype(T)
    end
    return false
end
_is_explicit(alg) = alg !== nothing && !_is_implicit(alg)

"""
    _alg_code(alg) -> (packages, code, note)

Constructor call of a solver. `code` is `nothing` for the automatic choice of `solve(prob)`; `note` names
options of the solver object that cannot be written as code.
"""
function _alg_code(alg)
    alg === nothing && return (String[], nothing, "")
    T = typeof(alg)
    nm = string(nameof(T))
    occursin("Default", nm) && return (String[], nothing, "")
    nm == "CompositeAlgorithm" && return _composite_code(alg)
    pkg = _solver_package(string(nameof(Base.moduleroot(parentmodule(T)))))
    if _inner_method(alg) !== nothing
        pkgs, inner, note = _alg_code(_inner_method(alg))
        return (unique([pkg; pkgs]), "$nm($(something(inner, "")))", note)
    end
    kws, lost = _constructor_options(alg)
    return ([pkg], "$nm($(join(kws, ", ")))", isempty(lost) ? "" : "options passed to $nm are not exported ($(join(lost, ", ")))")
end

# How a solver computes its Jacobian and solves linear systems: that changes the result by rounding or within the tolerance only, and
# `solve` itself fills some of it in.
const _LINEAR_ALGEBRA_OPTIONS = (:autodiff, :linsolve, :precs, :concrete_jac, :diff_type, :standardtag, :chunk_size, :thread, :threading)

# `(keywords, lost)`: the options in which a solver differs from one made without any, as code where that gives the same solver.
function _constructor_options(alg)
    make(kws) = try
        Base.typename(typeof(alg)).wrapper(; kws...)
    catch e
        e isa InterruptException && rethrow()
        nothing
    end
    names = filter(k -> !(k in _LINEAR_ALGEBRA_OPTIONS), collect(Symbol, fieldnames(typeof(alg))))
    differ(x) = Symbol[k for k in names if !(hasproperty(x, k) && _same_data(getfield(alg, k), getfield(x, k)))]
    plain = make((;))
    plain === nothing && return String[], ["all"]
    isempty(names) && return String[], fieldcount(typeof(alg)) == 0 && plain !== alg ? ["type parameters"] : String[]
    lost = differ(plain)
    isempty(lost) && return String[], String[]
    kws = [k => getfield(alg, k) for k in lost if getfield(alg, k) isa Union{Real, Symbol}]
    made = isempty(kws) ? nothing : make(NamedTuple(kws))
    made === nothing && return String[], string.(lost)
    return ["$k = $(last(_option_code(v)))" for (k, v) in kws], string.(differ(made))
end

# The automatic choice of `solve(prob)` has more than two methods. With two, one is for stiff parts, as in `AutoTsit5(Rodas5P())`.
function _composite_code(alg)
    length(alg.algs) > 2 && return [_solver_package("OrdinaryDiffEqDefault")], nothing, ""
    pkgs, codes = String[], String[]
    for x in alg.algs
        p, c, note = _alg_code(x)
        isempty(note) || return String[], "alg", "expects the algorithm of the run bound to `alg`"
        append!(pkgs, p)
        push!(codes, c)
    end
    first_ = nameof(typeof(alg.algs[1]))
    f = alg.choice_function
    # after a solve the switch keeps its counts, too
    usual = hasproperty(f, :maxstiffstep) && (f.maxstiffstep, f.maxnonstiffstep, Float64(f.nonstifftol), Float64(f.stifftol), Float64(f.dtfac), f.stiffalgfirst, f.switch_max) == (10, 3, 0.9, 0.9, 2.0, false, 5)
    usual && first_ in (:Tsit5, :DP5, :Vern6, :Vern7, :Vern8, :Vern9) && codes[1] == "$first_()" || return String[], "alg", "expects the algorithm of the run bound to `alg`"
    return unique(pkgs), "Auto$first_($(codes[2]))", ""
end

# Prefer the package the user actually loaded (umbrella packages re-export solver
# sublibraries such as `StochasticDiffEqHighOrder`, which may not be a direct dependency).
function _solver_package(pkg::String)
    # umbrellas first: `@reexport` also binds sublibrary module names in `Main`
    cands = ["DifferentialEquations"]
    startswith(pkg, "OrdinaryDiffEq") && push!(cands, "OrdinaryDiffEq")
    startswith(pkg, "StochasticDiffEq") && push!(cands, "StochasticDiffEq")
    push!(cands, pkg)
    for c in cands
        isdefined(Main, Symbol(c)) && return c
    end
    return startswith(pkg, "StochasticDiffEq") ? "StochasticDiffEq" : pkg
end
