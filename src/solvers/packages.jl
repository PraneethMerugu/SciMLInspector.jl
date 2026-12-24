# What has to be known about single packages. The rest of the code asks the functions here and names no solver package.
#
# Extensions add methods to the first group, for things that need code or types of the package. The second group goes by
# names: functions and closures of a package have no common type, and some of these packages are never loaded by us.

# Call a function that solver packages add methods to. A direct call would be compiled against the methods known
# when this package was built, and loading a solver would throw away that code and everything that calls it.
solver_call(f, args...; kwargs...) = Base.invokelatest(f, args...; kwargs...)

# --- answered by extensions ---------------------------------------------------------------

"""
    advance!(integrator)

Take one step, and end the run where `solve` would. The default is `step!`. Solvers whose `step!` goes past the end of the
time span have a method of their own.
"""
advance!(integ) = CommonSolve.step!(integ)

"""
    repair_algorithm(prob) -> Union{Nothing, SciMLBase.DAEInitializationAlgorithm}

The algorithm that solves the algebraic states again after an edit, and the derivatives of a fully implicit problem, and leaves the
other states alone. `nothing` until OrdinaryDiffEqNonlinearSolve is loaded.
"""
repair_algorithm(prob) = nothing

"""
    has_jumps(x) -> Bool

Whether an algorithm, a state or a callback belongs to a jump problem.
"""
has_jumps(x) = false

"""
    jump_problem(integrator)

A problem with the jumps of an integrator that the caller made, or `nothing` where they cannot be read.
"""
jump_problem(integ) = nothing

"""
    reset_jumps!(integrator)

Draw the next jump again: its time and the rates are stale after an edit.
"""
reset_jumps!(integ) = nothing

_has_jumps(x) = solver_call(has_jumps, x)::Bool

# --- known by name ------------------------------------------------------------------------

_root_name(x) = nameof(Base.moduleroot(parentmodule(typeof(x))))

# Generated code of symbolic models: it has scratch space, but no memory.
const _SYMBOLIC = (:ModelingToolkit, :ModelingToolkitBase, :Symbolics, :SymbolicUtils, :RuntimeGeneratedFunctions)
_is_generated(@nospecialize(x)) = _root_name(x) in _SYMBOLIC

# Solvers wrap the functions of callbacks; the wrapper holds a pointer to the function and must not be copied.
function _plain(@nospecialize(f))
    m = _root_name(f)
    m === :FunctionWrappersWrappers && hasproperty(f, :fw) && f.fw isa Tuple && !isempty(f.fw) && return _plain(first(f.fw))
    f isa SciMLBase.Void && return _plain(f.f)
    m === :FunctionWrappers && hasproperty(f, :obj) && return f.obj isa Base.RefValue ? _plain(f.obj[]) : _plain(f.obj)
    return f
end

# What a `SavingCallback` keeps is read by the user and not by the run.
_only_saves(c) = nameof(typeof(_plain(c.affect!))) === :SavingAffect
# A cache of DiffEqCallbacks is made anew at every start, and holds the state and the parameters of its run.
_is_cache(@nospecialize(x)) = ismutabletype(typeof(x)) && _root_name(x) === :DiffEqCallbacks
# Whether `initialize` only adds stops, allocates, or sets data that is put back afterwards. One of the user may do anything.
_is_known(@nospecialize(f)) = f === SciMLBase.INITIALIZE_DEFAULT || _root_name(f) in (:DiffEqCallbacks, :SciMLBase, :DiffEqBase) || _is_generated(f)

# The method inside `MethodOfSteps`, which solves delay problems with a solver for ODEs, or `nothing`.
_inner_method(alg) = nameof(typeof(alg)) === :MethodOfSteps ? alg.alg : nothing

# Initializations of a DAE that only look whether the state is consistent, and those that may go back to the initial values of the
# model: `DefaultInit` is one or the other. After an edit neither gives a state to go on from.
_only_checks(alg) = alg isa Union{SciMLBase.CheckInit, SciMLBase.NoInit}
_repairs(alg) = !(_only_checks(alg) || alg isa SciMLBase.OverrideInit || nameof(typeof(alg)) === :DefaultInit)
