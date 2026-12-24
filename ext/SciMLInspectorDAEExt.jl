"""
    SciMLInspectorDAEExt

After an edit of a live DAE its algebraic states are solved again. Loaded with OrdinaryDiffEqNonlinearSolve, which has the solver for it.
"""
module SciMLInspectorDAEExt

using OrdinaryDiffEqNonlinearSolve: BrownFullBasicInit
using SciMLBase: AbstractDEProblem
using SciMLInspector: SciMLInspector

SciMLInspector.repair_algorithm(::AbstractDEProblem) = BrownFullBasicInit()

end
