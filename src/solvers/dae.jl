# DAEs, with a mass matrix or fully implicit: an edit must keep the algebraic equations satisfied.

function _algebraic_rows(integ)
    integ.sol.prob isa SciMLBase.ODEProblem || return Int[]
    M = integ.f.mass_matrix
    M isa AbstractMatrix || return Int[]
    return [i for i in axes(M, 1) if all(iszero, view(M, i, :))]
end

# The algorithm for a run, unless it was asked to only check.
_repair_algorithm(prob) = solver_call(repair_algorithm, prob)
_repair_algorithm(a::AbstractRunAdapter) = _only_checks(get(a.init_kwargs, :initializealg, nothing)) ? nothing : _repair_algorithm(a.prob)
_way_out(prob) = _repair_algorithm(prob) === nothing ? "load OrdinaryDiffEqNonlinearSolve, or pass `init_kwargs = (; initializealg = ...)` to inspect, to have the algebraic states solved again" :
    "pass `init_kwargs = (; initializealg = BrownFullBasicInit())` to inspect to have the algebraic states solved again"

_is_implicit_dae(prob) = prob isa SciMLBase.AbstractDAEProblem
const _NO_REPAIR = "a fully implicit DAEProblem needs consistent derivatives to go on from a changed or saved state: load OrdinaryDiffEqNonlinearSolve, which computes them, and pass no `initializealg` that only checks"

# Whether the integrator re-solves inconsistent algebraic states itself after a change (BrownFullBasicInit,
# ShampineCollocationInit). The initialization of a ModelingToolkit model does not count: it goes back to the initial values.
function _repairs_algebraic(integ)
    return hasproperty(integ, :initializealg) && _repairs(integ.initializealg)
end

function _scalar_abstol(integ)
    tol = _integ_option(integ, :abstol, 1.0e-6)
    return Float64(tol isa Number ? tol : maximum(tol))
end

"""
    _dae_edit_error(integ, u = integ.u, p = integ.p, t = integ.t; repairs) -> Union{Nothing, String}

For a mass-matrix DAE whose initialisation only checks consistency (`repairs = false`), the
reason a candidate state `u` with parameters `p` at `t` must be rejected, or `nothing`.
"""
function _dae_edit_error(integ, u = integ.u, p = integ.p, t = integ.t; repairs::Bool = _repairs_algebraic(integ))
    rows = _algebraic_rows(integ)
    (isempty(rows) || repairs) && return nothing
    du = if SciMLBase.isinplace(integ.sol.prob)
        d = similar(u)
        integ.f(d, u, p, t)
        d
    else
        integ.f(u, p, t)
    end
    r = maximum(i -> abs(du[i]), rows)
    tol = _scalar_abstol(integ)
    r <= tol && return nothing
    return "the algebraic equations would be violated (residual $(_fmt(r)) > abstol $(_fmt(tol))) and this run only checks them: $(_way_out(integ.sol.prob))"
end
