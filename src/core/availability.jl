"""
    Availability(ok, reason)

Whether a capability can be used now, and if not, why: the UI shows `reason` instead of
failing. Build with `available()` or `unavailable(reason)`.
"""
struct Availability
    ok::Bool
    reason::String
    function Availability(ok::Bool, reason::AbstractString)
        ok || !isempty(reason) || throw(ArgumentError("an unavailable capability needs a reason"))
        return new(ok, String(reason))
    end
end
"""
    available() -> Availability
"""
available() = Availability(true, "")
"""
    unavailable(reason) -> Availability
"""
unavailable(reason::AbstractString) = Availability(false, reason)
