"""
    SciMLInspectorJumpProcessesExt

Live runs of pure jump problems end where `solve` ends them, and integrators of jump problems that the user made can be
rewound and forked. Loaded with JumpProcesses.
"""
module SciMLInspectorJumpProcessesExt

using CommonSolve: CommonSolve
using JumpProcesses: JumpProcesses
using SciMLBase: AbstractDEAlgorithm, CallbackSet, DECallback, DEIntegrator
using SciMLInspector: SciMLInspector

# `step!` goes to the next jump, also when that is after the end. Without one before the end, `solve!` only finishes the run.
function SciMLInspector.advance!(integ::JumpProcesses.SSAIntegrator)
    return JumpProcesses.should_continue_solve(integ) ? CommonSolve.step!(integ) : CommonSolve.solve!(integ)
end

_is_ours(x) = Base.moduleroot(parentmodule(typeof(x))) === JumpProcesses

SciMLInspector.has_jumps(::JumpProcesses.ExtendedJumpArray) = true      # the state, with the thresholds of the variable rates
SciMLInspector.has_jumps(alg::AbstractDEAlgorithm) = _is_ours(alg)
# the functions in the callbacks of jumps have no type in common, and some are closures
SciMLInspector.has_jumps(c::DECallback) = _is_ours(SciMLInspector._plain(c.condition)) || _is_ours(SciMLInspector._plain(c.affect!))

_jump_callbacks(integ) = filter(SciMLInspector._has_jumps, SciMLInspector._all_callbacks_of(integ))

function SciMLInspector.reset_jumps!(integ::DEIntegrator)
    isempty(_jump_callbacks(integ)) || JumpProcesses.reset_aggregated_jumps!(integ)
    return nothing
end

# An integrator holds the inner problem and the jumps as callbacks. They set themselves up again at every `init`, so that is all a new run needs.
# The declarations of the jumps are gone, which only matters for leaping methods.
function SciMLInspector.jump_problem(integ::DEIntegrator)
    set = CallbackSet(SciMLInspector._plain_callback.(_jump_callbacks(integ))...)
    return JumpProcesses.JumpProblem(integ.sol.prob, nothing, nothing, set, nothing, nothing, nothing, nothing, (;))
end

end
