# Solving a finished run again with other parameters or initial values.
#
# A solution stores its algorithm and the keywords of its problem, but not the keywords given to
# `solve`. Those come from the caller (`ResolveSettings`), or are assumed and checked first: the
# unchanged problem is solved once and compared with the run (`baseline_check`).
#
# Every solve starts from a private copy of the problem, because callbacks and jumps change what they
# are given. The solves run on another thread; what they report arrives on the task of the caller.

"""
    StopSignal(; time_limit = Inf)

Stops a running solve: `stop!` from any task, or by itself after `time_limit` seconds. It is
read after every accepted step, so it cannot interrupt a slow right-hand side or a series of rejected
steps. `signal.fired` is `:none`, `:cancelled` or `:timeout`.
"""
mutable struct StopSignal
    @atomic cancel_at::Float64    # `time()` from which the solve is not wanted any more
    const limit_at::Float64
    @atomic fired::Symbol
    yielded::Float64
end
StopSignal(; time_limit::Real = Inf) = StopSignal(Inf, time() + time_limit, :none, time())

"""
    stop!(signal; at = -Inf)

Stop the solve that uses `signal`, or let it go on until the time `at` (as `time()` counts).
"""
stop!(s::StopSignal; at::Real = -Inf) = (@atomic s.cancel_at min Float64(at); s)

function _check!(s::StopSignal, now::Float64 = time())
    now >= (@atomic s.cancel_at) ? (@atomic s.fired = :cancelled) : now >= s.limit_at && (@atomic s.fired = :timeout)
    return (@atomic s.fired) !== :none
end

# The condition of the callback that ends a solve. It gives way every few milliseconds, so the page
# also answers when Julia has a single thread.
function (s::StopSignal)(u, t, integrator)
    now = time()
    if now - s.yielded > 0.004
        yield()
        s.yielded = now = time()
    end
    return _check!(s, now)
end
