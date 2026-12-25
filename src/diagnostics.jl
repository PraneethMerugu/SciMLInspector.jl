# Trait 3 defaults (SciML numerical-health checks) and the adapter-level expression API.

# Optional adapter accessors with neutral defaults so plugin adapters only implement what
# they have.
problem_of(::AbstractRunAdapter) = nothing
stats_of(::AbstractRunAdapter) = nothing
retcode_of(::AbstractRunAdapter) = nothing
algorithm_of(::AbstractRunAdapter) = nothing
is_field(::AbstractRunAdapter) = false
invariants_of(a::AbstractRunAdapter) = hasproperty(a, :invariants) ? a.invariants : String[]

compile_symbolic_expr(a::AbstractRunAdapter, s::AbstractString) = parse_safe_expr(s, inspectable_symbols(a))

"""
    evaluate_expr(adapter, cexpr::CompiledExpr, frame::Integer)

Evaluate a compiled expression at `frame` of `adapter`.
"""
function evaluate_expr(a::AbstractRunAdapter, c::CompiledExpr, frame::Integer)
    return eval_compiled(c, d -> evaluate_symbol(a, d, frame))
end

const REJECT_RATIO_WARN = 0.3
const DT_COLLAPSE_RTOL = 1.0e-10
const DT_COLLAPSE_DROP = 1.0e3        # and this much smaller than a step before: solvers start with small steps

_largest_step(ts) = maximum(i -> abs(Float64(ts[i]) - Float64(ts[i - 1])), 2:length(ts); init = 0.0)

# The smallest step that is tiny against the span and against a step before it, or `nothing`. After an event (a time saved
# twice) the solver starts anew. Runs may go backwards in time.
function _collapsed_step(ts, span::Real)
    before, best = 0.0, Inf
    for i in 2:length(ts)
        dt = abs(Float64(ts[i]) - Float64(ts[i - 1]))
        dt == 0 && (before = 0.0; continue)
        dt < DT_COLLAPSE_RTOL * span && dt * DT_COLLAPSE_DROP < before && (best = min(best, dt))
        before = max(before, dt)
    end
    return isfinite(best) ? best : nothing
end

# Plots have about seven digits for a time. A short run at a late time then has only a few places on its axis.
function _time_axis_item!(out, ts)
    length(ts) >= 3 || return out
    span, late = abs(Float64(ts[end]) - Float64(ts[1])), max(abs(Float64(ts[1])), abs(Float64(ts[end])))
    (isfinite(late) && 0 < span < 500 * eps(Float32(late))) || return out
    push!(out, DiagnosticItem(:warn, "time axis", "plots cannot tell times closer than $(_fmt(Float64(eps(Float32(late))))) apart at t = $(_fmt(late)), so this run of length $(_fmt(span)) looks like stairs or a line: let the time of the model start near 0"))
    return out
end

_fmt(x::Real; d = 4) = isfinite(x) ? string(round(Float64(x); sigdigits = d)) : string(x)
_fmt(x) = string(x)

"""
    short_error(e; maxlen = 240) -> String

One readable line for a UI message: the message of `SafeExprError`/`ArgumentError`, the reason
of a parse error, otherwise `showerror` with its lines joined (never cut at the first newline,
which leaves messages such as `DomainError with -1.95:` without their explanation).
"""
function short_error(e; maxlen::Integer = 240)
    msg = if e isa SafeExprError || e isa ArgumentError
        e.msg
    elseif e isa Meta.ParseError
        "Parse error: " * _parse_reason(e.msg)
    else
        sprint(showerror, e)
    end
    s = join(filter(!isempty, strip.(split(msg, '\n'))), " ")
    return length(s) > maxlen ? first(s, maxlen - 1) * "…" : s
end

function _finite_state(u::AbstractArray)
    for x in u
        x isa Number || continue
        isfinite(x) || return false
    end
    return true
end
_finite_state(u::Number) = isfinite(u)
_finite_state(::Any) = true

function _retcode_item(rc, alg = nothing)
    rc === nothing && return nothing
    if rc == SciMLBase.ReturnCode.Default
        return DiagnosticItem(:info, "retcode", "Default (integration in progress)")
    elseif SciMLBase.successful_retcode(rc)
        return DiagnosticItem(:ok, "retcode", string(Symbol(rc)))
    end
    name = string(Symbol(rc))
    hint = if rc == SciMLBase.ReturnCode.DtLessThanMin
        " · dt fell below dtmin (stiffness or a singularity)"
    elseif rc == SciMLBase.ReturnCode.MaxIters
        _is_implicit(alg) ? " · maxiters reached (raise maxiters)" : " · maxiters reached (raise maxiters or use a stiff solver)"
    elseif rc == SciMLBase.ReturnCode.Unstable
        " · instability detected (NaN/Inf or unbounded growth)"
    else
        ""
    end
    return DiagnosticItem(:error, "retcode", name * hint)
end

function _stats_items!(out, s, baseline, alg = nothing)
    s === nothing && return out
    na, nr, nf = _stat(s, :naccept), _stat(s, :nreject), _stat(s, :nf)
    tot = na + nr
    if tot > 0
        ratio = nr / tot
        lvl = ratio > REJECT_RATIO_WARN ? :warn : :ok
        msg = "$nr/$tot rejected ($(round(100ratio; digits = 1))%)"
        # a solver counts rejected steps but does not say why it rejected them
        jumps = "jumps of the equations in time (give their times as `tstops`)"
        ratio > REJECT_RATIO_WARN && (msg *= _is_implicit(alg) ? " · possible causes: $jumps or fast changes of the solution" :
            " · possible causes: $jumps, or stiffness (try a stiff solver, e.g. Rodas5P)")
        push!(out, DiagnosticItem(lvl, "steps", msg))
    end
    nf > 0 && push!(out, DiagnosticItem(:info, "f evals", string(nf)))
    if baseline !== nothing
        dna, dnr = na - baseline.naccept, nr - baseline.nreject
        push!(out, DiagnosticItem(:info, "since mark", "+$dna accepted · +$dnr rejected"))
    end
    return out
end

# Explicit solvers on a stiff problem often reject almost nothing: the steps just stay at the edge of the
# solver's stability region. There, step size times the fastest rate of the problem is about 2 to 4.5
# (the reach of explicit Runge-Kutta methods along the negative real axis).
const STABILITY_BAND = (2.0, 4.5)
const STABILITY_MIN_STEPS = 100
const STABILITY_SAMPLES = 15

function _stability_item!(out, a::SolutionAdapter)
    limited = get!(() -> _stability_limited(a), a.dense_cache, :stability)
    limited && push!(out, DiagnosticItem(:warn, "stiffness", "the step size is limited by stability, not accuracy: a stiff solver (e.g. Rodas5P) may need far fewer steps"))
    return out
end

function _stability_limited(a::SolutionAdapter)
    sol, prob = a.sol, a.prob
    (prob isa SciMLBase.ODEProblem && _is_explicit(algorithm_of(a)) && eltype(first(sol.u)) <: AbstractFloat) || return false
    _whole_state(a, first(sol.u)) || return false      # the right-hand side needs all of it
    n = length(sol.t) - 1
    # only where every step was saved are the saved times the steps
    (n >= STABILITY_MIN_STEPS && _stat(stats_of(a), :naccept) == n) || return false
    p = parameters_of(a)
    idx = unique(round.(Int, range(1, n; length = STABILITY_SAMPLES + 2)))[2:(end - 1)]
    return try
        hits = count(i -> STABILITY_BAND[1] <= abs(sol.t[i + 1] - sol.t[i]) * _fastest_rate(prob, sol.u[i], p, sol.t[i]) <= STABILITY_BAND[2], idx)
        hits >= 0.6 * length(idx)
    catch e
        e isa InterruptException && rethrow()
        false
    end
end

# Size of the largest eigenvalue of the Jacobian at `u`, by power iteration on finite differences.
function _fastest_rate(prob, u::AbstractArray, p, t; iterations = 20)
    f(x) = SciMLBase.isinplace(prob) ? (dx = zero(x); prob.f(dx, x, p, t); dx) : prob.f(x, p, t)
    norm2(x) = sqrt(sum(abs2, x))
    f0, scale = f(u), max(norm2(u), 1.0)
    v = u .* 0 .+ reshape([sin(1.0 + 7i) for i in 1:length(u)], size(u))
    v = v ./ norm2(v)
    rates = Float64[]
    for _ in 1:iterations
        e = sqrt(eps(Float64(1))) * scale
        w = (f(u .+ e .* v) .- f0) ./ e
        r = norm2(w)
        (isfinite(r) && r > 0) || return 0.0
        push!(rates, r)
        v = w ./ r
    end
    # complex pairs make single ratios oscillate: average the last ones
    return exp(sum(log, rates[(end - 7):end]) / 8)
end

function _scan_nonfinite(a::SolutionAdapter)
    a.scan !== nothing && return a.scan
    first_bad, nbad = 0, 0
    for (i, u) in enumerate(a.sol.u)
        if !_finite_state(u)
            nbad += 1
            first_bad == 0 && (first_bad = i)
        end
    end
    a.scan = (first_bad, nbad)
    return a.scan
end

const MAX_DRIFT_FRAMES = 2000

# (max relative drift, frame of the max, sampled?) over the run. Saved solutions are scanned
# once and cached; other runs scan at most MAX_DRIFT_FRAMES evenly spaced frames.
function _max_drift(a::AbstractRunAdapter, c, src, v0, scale)
    n = frame_count(a)
    key = (:drift, src, n)
    cache = a isa SolutionAdapter ? a.dense_cache : nothing
    cache !== nothing && haskey(cache, key) && return cache[key]
    idx = a isa SolutionAdapter ? collect(1:n) : plot_indices(n; maxn = MAX_DRIFT_FRAMES)
    best, bi = 0.0, 0
    for i in idx
        v = evaluate_expr(a, c, i)
        v isa Real || continue
        d = abs(v - v0) / scale
        if !isfinite(d)              # NaN/Inf: the invariant broke down here
            best, bi = Inf, i
            break
        elseif d > best
            best, bi = d, i
        end
    end
    res = (best, bi, length(idx) < n)
    cache === nothing || (cache[key] = res)
    return res
end

const INVARIANT_CANCELS = 0.01        # a start value this small a share of its terms is no scale
const MAX_SCALE_FRAMES = 200

# Size of the largest term of a sum, with `value_of(desc)` the symbols, or of the whole expression where it is not a sum.
function _term_size(n::SENode, value_of)
    n isa SECall && n.name in (:+, :-) && return maximum(q -> _term_size(q, value_of), n.args)
    v = _ev(n, value_of)
    return v isa Number && isfinite(v) ? Float64(abs(v)) : 0.0
end

# `(scale, what it is)` for the drift of an invariant that starts at `v0`: its start value, or where that is (nearly) zero
# the largest term in the run, because rounding and tolerances are relative to the terms.
function _invariant_scale(a::AbstractRunAdapter, c::CompiledExpr, v0::Real)
    size_ = _term_size(c.root, d -> start_value(a, d))
    abs(v0) > 0 && abs(v0) >= INVARIANT_CANCELS * size_ && return Float64(abs(v0)), "rel. drift"
    size_ = maximum(i -> _term_size(c.root, d -> evaluate_symbol(a, d, i)), plot_indices(frame_count(a); maxn = MAX_SCALE_FRAMES); init = size_)
    size_ > 0 || return 1.0, "abs. drift"
    return size_, "starts near 0, so relative to its largest term ($(_fmt(size_; d = 3))): drift"
end

function _invariant_items!(out, a::AbstractRunAdapter, frame::Integer)
    for src in invariants_of(a)
        item = try
            c = compile_symbolic_expr(a, src)
            v0 = eval_compiled(c, d -> start_value(a, d))
            v = evaluate_expr(a, c, frame)
            (v0 isa Real && v isa Real) || throw(SafeExprError("invariant must be scalar"))
            scale, how = _invariant_scale(a, c, v0)
            drift = abs(v - v0) / scale
            # the worst drift over the run, not only at the cursor
            dmax, imax, sampled = _max_drift(a, c, src, v0, scale)
            lvl = max(drift, dmax) > 1.0e-3 ? :warn : :ok
            ts = run_times(a)
            where = imax == 0 ? "" : "; max $(_fmt(dmax; d = 3)) at $(time_label(a)) = $(_fmt(ts[imax]))$(sampled ? " (sampled frames)" : "")"
            DiagnosticItem(lvl, "drift", "$(src): $how $(_fmt(drift; d = 3)) here$where, vs the start")
        catch e
            DiagnosticItem(:warn, "drift", "$(src): " * short_error(e))
        end
        push!(out, item)
    end
    return out
end

# The first time at which a saved run had events that only rounding keeps apart, or `nothing`. An event saves its time twice. Several
# callbacks may well act at exactly one time, so only a time that was saved very often counts by itself.
function _repeated_in(ts::AbstractVector{<:Real})
    last, saves = nothing, 1
    for i in 2:length(ts)
        saves = ts[i] == ts[i - 1] ? saves + 1 : 1
        saves == 2 && last !== nothing && _same_moment(last, ts[i]) && return Float64(ts[i])
        saves == 2 && (last = ts[i])
        saves > 20 && return Float64(ts[i])
    end
    return nothing
end

"""
    sciml_diagnostics(adapter, frame) -> Vector{DiagnosticItem}

Built-in numerical health checks: return code (with hints for `DtLessThanMin`, `MaxIters`,
`Unstable`), step rejection ratio (warns above 30%, with possible causes), RHS evaluation count,
collapse of the step size after the start, events that were found again, NaN/Inf scan, times that plots cannot tell apart, and drift of declared invariants.
"""
function sciml_diagnostics(a::AbstractRunAdapter, frame::Integer)
    out = DiagnosticItem[]
    it = _retcode_item(retcode_of(a), algorithm_of(a))
    it === nothing || push!(out, it)
    _stats_items!(out, stats_of(a), nothing, algorithm_of(a))
    return out
end

function sciml_diagnostics(a::SolutionAdapter, frame::Integer)
    out = DiagnosticItem[]
    it = _retcode_item(retcode_of(a), algorithm_of(a))
    it === nothing || push!(out, it)
    _stats_items!(out, stats_of(a), nothing, algorithm_of(a))
    _stability_item!(out, a)
    ts = a.sol.t
    span = abs(Float64(ts[end]) - Float64(ts[1]))
    dt = _collapsed_step(ts, span)
    again = _repeated_in(ts)
    again === nothing || push!(out, DiagnosticItem(:warn, "events", _repeated_event(again)))
    dt === nothing || push!(out, DiagnosticItem(:warn, "dt", "saved-step collapse: min Δt = $(_fmt(dt)) (span $(_fmt(span)))"))
    _time_axis_item!(out, ts)
    first_bad, nbad = _scan_nonfinite(a)
    if nbad > 0
        push!(out, DiagnosticItem(:error, "NaN/Inf", "$nbad frame(s) non-finite; first at t = $(_fmt(ts[first_bad]))"))
    else
        push!(out, DiagnosticItem(:ok, "NaN/Inf", "all $(length(ts)) frames finite"))
    end
    _invariant_items!(out, a, frame)
    return out
end

function sciml_diagnostics(a::IntegratorAdapter, frame::Integer)
    out = DiagnosticItem[]
    integ = a.integ
    it = _retcode_item(integ_retcode(integ), a.alg)
    it === nothing || push!(out, it)
    push!(out, DiagnosticItem(:info, "step", "t = $(_fmt(integ.t)) · dt = $(_fmt(integ.dt))"))
    _stats_items!(out, _integ_stats(integ), a.stats_baseline, a.alg)
    tf = tspan_end(integ)
    t0 = isempty(a.ts) ? Float64(integ.t) : a.ts[1]
    span = abs(tf - t0)
    dt = abs(Float64(integ.dt))
    if isfinite(span) && span > 0 && 0 < dt < DT_COLLAPSE_RTOL * span && _largest_step(a.ts) > DT_COLLAPSE_DROP * dt
        push!(out, DiagnosticItem(:warn, "dt", "dt collapse: dt = $(_fmt(integ.dt)) ≪ span $(_fmt(span))"))
    end
    isempty(a.repeated) || push!(out, DiagnosticItem(:warn, "events", _repeated_event(a.repeated[1])))
    _time_axis_item!(out, a.ts)
    if _finite_state(integ.u)
        push!(out, DiagnosticItem(:ok, "NaN/Inf", "current state finite"))
    else
        push!(out, DiagnosticItem(:error, "NaN/Inf", "current state has NaN/Inf"))
    end
    _invariant_items!(out, a, frame)
    return out
end

function sciml_diagnostics(a::SummaryRunAdapter, frame::Integer)
    out = DiagnosticItem[]
    it = _retcode_item(a.retcode)
    it === nothing || push!(out, it)
    nbad = count(!isfinite, a.values)
    push!(
        out, nbad == 0 ? DiagnosticItem(:ok, "NaN/Inf", "$(length(a.values)) metrics finite") :
            DiagnosticItem(:error, "NaN/Inf", "$nbad metric(s) non-finite")
    )
    return out
end

function sciml_diagnostics(a::EnsembleAdapter, frame::Integer)
    out = DiagnosticItem[]
    n = member_count(a)
    nfail = count(!, a.ok)
    if nfail == 0
        push!(out, DiagnosticItem(:ok, "members", "$n members, all successful"))
    else
        rcs = Dict{String, Int}()
        for (m, ok) in zip(a.members, a.ok)
            ok && continue
            rc = retcode_of(m)
            k = rc === nothing ? "non-finite" : string(Symbol(rc))
            rcs[k] = get(rcs, k, 0) + 1
        end
        detail = join(["$k ×$v" for (k, v) in sort!(collect(rcs); by = last, rev = true)], ", ")
        push!(out, DiagnosticItem(:error, "members", "$nfail of $n failed ($detail); excluded from condition means"))
    end
    sizes = [length(cg.members) for cg in a.conditions]
    rep = minimum(sizes) == maximum(sizes) ? "$(sizes[1])" : "$(minimum(sizes))–$(maximum(sizes))"
    push!(out, DiagnosticItem(:info, "conditions", "$(length(a.conditions)) condition(s) × $rep member(s)"))
    if isempty(a.axes)
        push!(out, DiagnosticItem(:info, "sweep", "no swept parameters or initial states (replicate ensemble)"))
    else
        for ax in a.axes
            ax.source === :start && (push!(out, DiagnosticItem(:info, "sweep", "$(length(unique(ax.values))) different start states")); continue)
            lo, hi = extrema(ax.values)
            nu = length(unique(ax.values))
            push!(out, DiagnosticItem(:info, "sweep", "$(ax.label): $nu values in [$(_fmt(lo)), $(_fmt(hi))]" * (ax.source === :initial ? " (initial state)" : "")))
        end
    end
    for note in a.notes
        push!(out, DiagnosticItem(:warn, "note", note))
    end
    return out
end

domain_diagnostics(a::AbstractRunAdapter, frame::Integer; entity = nothing) = sciml_diagnostics(a, frame)
