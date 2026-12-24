"""
    attempt(f, default, what)

`f()`, or `default` when it fails. For questions that some models, solvers or notebooks cannot answer, where going on without the
answer is right and nothing the user sees becomes wrong. `what` names the question in the debug log (`JULIA_DEBUG=SciMLInspector`).
Everything else should fail, or show its message in the page.
"""
function attempt(f, default, what::AbstractString)
    return try
        f()
    catch e
        e isa InterruptException && rethrow()
        @debug "SciMLInspector goes on without $what" exception = (e, catch_backtrace())
        default
    end
end
