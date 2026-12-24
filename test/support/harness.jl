# One set of checks for every kind of run that is listed as supported (see cases.jl).
#
# The reference never comes from this package. A run is compared with a plain `solve` of a fresh problem; an edit made while
# steering is compared with a plain `solve` in which a `DiscreteCallback` makes the same change at the same time. Adaptive
# runs are measured against an accurate solution from another solver, and may be off by a multiple of what the plain
# `solve` with the same options is off. Everything else has to agree to rounding.
module SupportHarness

using SciMLInspector, SciMLBase, CommonSolve
using SciMLBase: CallbackSet, DiscreteCallback, remake, solve
using SymbolicIndexingInterface: SymbolicIndexingInterface as SII
using StaticArrays: SArray, setindex
using OrdinaryDiffEqVerner: Vern9
using CairoMakie: CairoMakie
include(joinpath(@__DIR__, "..", "export_sandbox.jl"))
const SI = SciMLInspector

export Case, Outcome, run_case, Moments

"""Mean and variance of the first component at the end of a run that continues from `u` at `t` with parameters `p`."""
struct Moments
    f::Function          # (u, p, t, tf) -> (mean, variance)
    n::Int
end

Base.@kwdef struct Case
    name::String
    group::Symbol
    prob::Function                       # makes a fresh problem each time
    alg::Any = nothing                   # a function that makes the algorithm, or nothing for the default one
    kw::Function = () -> (;)             # options of `solve` and `init`
    compare::Symbol = :accurate          # :accurate, :same (fixed steps, maps) or :noise
    truth::Any = () -> Vern9(; lazy = false)     # a lazy interpolant would use the last parameters for the whole run
    truth_kw::NamedTuple = (; reltol = 1.0e-11, abstol = 1.0e-11)
    editp::Any = nothing                 # `p -> new p`, when the default does not fit
    value::Any = nothing                 # new value of that parameter
    param::Union{Nothing, Symbol} = nothing   # the parameter to edit, else the first
    middle::Float64 = 0.4                # where edits, forks and checkpoints happen, as a share of the time span
    ref_kw::NamedTuple = (;)             # what the plain solve needs in addition
    # An edit is a new solve from the edited state and not a callback. For symplectic solvers, which go on with the old derivative
    # after a callback, and for ModelingToolkit DAEs, which go back to their initial values after one.
    restarts::Bool = false
    edit_state::Bool = true
    moments::Union{Nothing, Moments} = nothing
    sys::Any = nothing
    skip::Vector{Symbol} = Symbol[]
end

"""`status`: `:ok`, `:labeled` (other numbers, and the label says so), `:refused`, `:wrong`, `:error`, `:na`."""
struct Outcome
    case::String
    op::Symbol
    status::Symbol
    claim::String
    off::Float64
    note::String
end

struct Refused <: Exception
    msg::String
end
struct LiveError <: Exception
    msg::String
end
struct NotApplicable <: Exception end
Base.showerror(io::IO, e::LiveError) = print(io, "the live run stopped: ", e.msg)

# ---- references ----------------------------------------------------------------------------

const SAVING = (:saveat, :save_idxs, :save_everystep, :save_start, :save_end, :save_on, :dense)
_without(kw::NamedTuple, ks) = Base.structdiff(kw, NamedTuple{ks})
_joined(kw, cb) = merge(kw, (; callback = haskey(kw, :callback) ? CallbackSet(kw.callback, cb) : cb))
_solve(prob, alg, kw) = alg === nothing ? solve(prob; kw...) : solve(prob, alg; kw...)
_alg(x) = x === nothing ? nothing : x()

"""The run a user would get from `solve`, with `edit!(integrator)` applied at time `at`."""
function reference(c::Case; accurate::Bool, at = nothing, edit! = nothing, seed = nothing)
    kw = _without(c.kw(), SAVING)
    accurate && (kw = merge(_without(kw, (:reltol, :abstol, :dt, :adaptive, :initializealg)), c.truth_kw))
    kw = merge(kw, c.ref_kw)
    if edit! !== nothing
        c.restarts && return _in_two_parts(c, kw, at, edit!; accurate)
        # `tstops` given to `solve` replace those of the problem
        own = get(kw, :tstops, get(_kwargs(c.prob()), :tstops, Float64[]))
        kw = _joined(kw, DiscreteCallback((u, t, i) -> t == at, edit!))
        kw = merge(kw, (; tstops = vcat(collect(own), at)))
    end
    return _solve(c.prob(), _alg(accurate ? c.truth : c.alg), kw)
end

_kwargs(prob) = prob isa SciMLBase.AbstractJumpProblem ? merge(NamedTuple(prob.prob.kwargs), NamedTuple(prob.kwargs)) : NamedTuple(prob.kwargs)

struct TwoParts
    t::Vector{Float64}
    u::Vector{Any}
    parts::Tuple
end
TwoParts(t, u) = TwoParts(t, u, ())
(s::TwoParts)(t) = first(s.parts).t[end] >= t ? first(s.parts)(t) : last(s.parts)(t)
function _in_two_parts(c, kw, at, edit!; accurate)
    alg() = _alg(accurate ? c.truth : c.alg)
    prob = c.prob()
    one = _solve(remake(prob; tspan = (prob.tspan[1], at)), alg(), kw)
    plain = SciMLBase.has_initialization_data(prob.f) ? (; build_initializeprob = false) : (;)
    i = init(remake(c.prob(); u0 = copy(one.u[end]), plain...), alg(); kw...)
    edit!(i)
    two = _solve(remake(c.prob(); u0 = copy(i.u), p = i.p, tspan = (at, prob.tspan[2]), plain...), alg(), kw)
    return TwoParts([one.t[1:(end - 1)]; two.t], [one.u[1:(end - 1)]; two.u], (one, two))
end

_vec(u::Number) = [u]
_vec(u) = collect(vec(u isa AbstractArray ? collect(Iterators.flatten((u,))) : u))
# the range of each component; a run may change how many there are
function _scale(us)
    return map(1:maximum(length, us)) do k
        xs = [u[k] for u in us if length(u) >= k]
        max(1.0e-3 * maximum(abs, xs), maximum(real, xs) - minimum(real, xs), 1.0e-9)
    end
end
_off(u, r, scale) = length(u) == length(r) ? maximum(abs.(u .- r) ./ view(scale, 1:length(u))) : Inf

# times at which the reference jumps
_jumps(sol) = [sol.t[i] for i in 2:length(sol.t) if sol.t[i] == sol.t[i - 1]]

"""Largest distance from `ref`, as a share of the range of each component."""
function distance(ts, us, ref; same::Bool, window = 1.0e-5)
    isempty(ts) && return Inf
    rs = _vec.(ref.u)
    scale, span = _scale(rs), abs(ref.t[end] - ref.t[1])
    worst = 0.0
    if same
        near(x, t) = abs(x - t) <= 1.0e-9 * max(span, abs(t))
        for (i, (t, u)) in enumerate(zip(ts, us))
            # an event saves its time twice: before and after, counted from the last one
            later = count(j -> near(ts[j], t), (i + 1):length(ts))
            ks = findall(x -> near(x, t), ref.t)
            isempty(ks) && return Inf
            # how often depends on the callbacks, also on those that do nothing: then only the last state counts
            before = count(j -> near(ts[j], t), 1:i)
            before + later == length(ks) || later == 0 || continue
            k = ks[end - later * (before + later == length(ks))]
            worst = max(worst, _off(_vec(u), rs[k], scale))
        end
    else
        jumps, lo, hi = _jumps(ref), minmax(ref.t[1], ref.t[end])...
        used = 0
        for (t, u) in zip(ts, us)
            any(x -> abs(x - t) < window * span, jumps) && continue
            lo <= t <= hi || (abs(t - clamp(t, lo, hi)) < window * span ? continue : return Inf)
            used += 1
            worst = max(worst, _off(_vec(u), _vec(ref(t)), scale))
        end
        used == 0 && return NaN
    end
    return worst
end

# ---- driving a live run ----------------------------------------------------------------------

_open(c::Case) = c.alg === nothing ? inspect(c.prob(); init_kwargs = c.kw()) : inspect(c.prob(), c.alg(); init_kwargs = c.kw())
_integ(v) = SI.active_integ(v.controller)
_adapter(v) = SI.live_adapter(v.controller)
_item(v) = SI.active_item(v.state)
_dir(c) = (s = _span(c); s[2] < s[1] ? -1 : 1)
_span(c) = (p = c.prob(); p = p isa SciMLBase.AbstractJumpProblem ? p.prob : p; Float64.(p.tspan))
_at(c, x) = (s = _span(c); s[1] + x * (s[2] - s[1]))

# Play and the buttons of the page run in tasks of their own
_go!(c, v, t = nothing) = Base.invokelatest(fetch, @async _go_here!(c, v, t))
function _go_here!(c, v, t; most = 200_000)
    ctrl = v.controller
    while most > 0 && !SI.integrator_finished(_integ(v)) && (t === nothing || _dir(c) * _integ(v).t < _dir(c) * t)
        step!(ctrl, t === nothing ? 25 : 1)
        most -= 1
        ctrl.status[] === :error && throw(LiveError(ctrl.last_error[]))
    end
    most > 0 || throw(LiveError("no end after many steps"))
    return _integ(v)
end

_params(a) = filter(d -> d.kind === :parameter && d.tunable, SI.inspectable_symbols(a))
_states(a) = filter(d -> d.kind === :state, SI.inspectable_symbols(a))

# the change of the first parameter, as the package is asked for it and as a user would write it
struct ParameterChange
    name::Symbol
    value::Float64
    new::Function      # p -> p with the change
end
function parameter_change(c::Case, a)
    ds = _params(a)
    isempty(ds) && throw(NotApplicable())
    d = c.param === nothing ? first(ds) : only(d for d in ds if d.name === c.param)
    old = Float64(SI.evaluate_symbol(a, d, 1))
    val = c.value === nothing ? 0.8old : Float64(c.value)
    return ParameterChange(d.name, val, c.editp === nothing ? (p -> _first_changed(p, val)) : (p -> c.editp(p, val)))
end
_first_changed(p::Number, x) = oftype(p, x)
_first_changed(p::NamedTuple, x) = merge(p, NamedTuple{(first(keys(p)),)}((x,)))
_first_changed(p::SArray, x) = setindex(p, x, 1)
_first_changed(p::AbstractArray, x) = (q = copy(p); q[1] = x; q)
_first_changed(p::Tuple, x) = (x, Base.tail(p)...)
_first_changed(p, x) = throw(ArgumentError("the case needs `editp` for a $(typeof(p))"))
_edit!(ch::ParameterChange) = i -> (i.p = ch.new(i.p); nothing)

function state_change(c::Case, a)
    c.edit_state || throw(NotApplicable())
    ds = _states(a)
    isempty(ds) && throw(NotApplicable())
    d = first(ds)
    integ = a.integ
    k = d.key isa Integer ? Int(d.key) : Int(SII.variable_index(integ, d.key))
    old = _vec(integ.u)[k]
    x = old isa Integer ? old + 3 : old isa Real ? old + 0.1 * max(abs(old), 0.1) : throw(NotApplicable())
    change!(i) = (i.u isa Number ? (i.u = oftype(i.u, x)) : i.u isa SArray ? (i.u = setindex(i.u, x, k)) : (i.u[k] = x); nothing)
    return d.name => Float64(x), change!
end

# ---- verdicts ---------------------------------------------------------------------------------

_claim(it) = SI.faith_label(SI.item_faithfulness(it))
_level(it) = SI.item_faithfulness(it).level
_promises(it) = _level(it) in (SI.Exact, SI.AssumedOptions)

const SLACK = 50
struct Allowed
    accurate::Float64
end
"""How far the plain `solve` with the options of the case is from the truth."""
function allowance(c::Case; kw...)
    c.compare === :accurate || return Allowed(0.0)
    truth, plain = reference(c; accurate = true, kw...), reference(c; accurate = false, kw...)
    d = distance(plain.t, plain.u, truth; same = false)
    return Allowed(SLACK * d + 1.0e-7)
end
_limit(c, al::Allowed) = c.compare === :accurate ? al.accurate : 1.0e-9

function _verdict(c, op, it, off, limit; note = "")
    off <= limit && return Outcome(c.name, op, :ok, _claim(it), off, note)
    return Outcome(c.name, op, _promises(it) ? :wrong : :labeled, _claim(it), off, note)
end

# compares a live run with its reference, from the first frame of the active item on
function _against(c, op, v, al; at = nothing, edit! = nothing)
    a, it = _adapter(v), _item(v)
    if c.compare === :noise
        ref = at === nothing ? reference(c; accurate = false) : nothing
        ref === nothing && return Outcome(c.name, op, :ok, _claim(it), NaN, "noise: numbers not compared")
        return _verdict(c, op, it, distance(a.ts, a.us, ref; same = true), 1.0e-9)
    end
    ref = reference(c; accurate = c.compare === :accurate, at, edit!)
    off = distance(a.ts, a.us, ref; same = c.compare === :same)
    edit! === nothing || (al = Allowed(max(al.accurate, allowance(c; at, edit!).accurate)))
    ended = abs(a.ts[end] - ref.t[end]) <= 1.0e-4 * abs(ref.t[end] - ref.t[1])
    return _verdict(c, op, it, ended ? off : Inf, _limit(c, al); note = ended ? "" : "ended at $(a.ts[end]), reference at $(ref.t[end])")
end

# runs the script of the active item and compares it with what the view shows
function _script(c, op, v, al)
    it, a = _item(v), _adapter(v)
    level = _level(it)
    level in (SI.SameDistribution, SI.NotReproducible) && c.compare !== :noise && return Outcome(c.name, op, :labeled, _claim(it), NaN, "script not run")
    text = export_item(v.state; plot = false)
    level === SI.NotReproducible && return Outcome(c.name, op, :labeled, _claim(it), NaN, "script not run")
    m = run_script(text, c.prob(); c.sys, options = c.kw())
    sol = Base.invokelatest(getglobal, m, :sol)
    level === SI.SameDistribution && return Outcome(c.name, op, :labeled, _claim(it), NaN, "script runs, other noise")
    off = Base.invokelatest(distance, a.ts, a.us, sol; same = c.compare !== :accurate)
    return _verdict(c, op, it, off, _limit(c, al))
end

# ---- operations --------------------------------------------------------------------------------

function _live_ops(c::Case, al, emit)
    ops = Pair{Symbol, Function}[
        :live => v -> (_go!(c, v); _against(c, :live, v, al)),
        :edit => function (v)
            _go!(c, v, _at(c, c.middle))
            ch, t = parameter_change(c, _adapter(v)), _integ(v).t
            SI.set_parameter!(v.controller, ch.name, ch.value)
            _go!(c, v)
            _against(c, :edit, v, al; at = t, edit! = _edit!(ch))
        end,
        :fork => function (v)
            _go!(c, v, _at(c, c.middle))
            SI.fork!(v.controller)
            t = _integ(v).t
            _go!(c, v)
            _against(c, :fork, v, al; at = c.compare === :noise ? t : nothing)
        end,
        :parent_of_fork => function (v)
            _go!(c, v, _at(c, c.middle))
            SI.fork!(v.controller)
            _go!(c, v, _at(c, 1.5 * c.middle))
            SI.steer!(v.controller, :A)
            _go!(c, v)
            _against(c, :parent_of_fork, v, al)
        end,
        :fork_param => function (v)
            _go!(c, v, _at(c, c.middle))
            ch, t = parameter_change(c, _adapter(v)), _integ(v).t
            SI.fork!(v.controller; edits = [ch.name => ch.value])
            _go!(c, v)
            _against(c, :fork_param, v, al; at = t, edit! = _edit!(ch))
        end,
        :fork_state => function (v)
            _go!(c, v, _at(c, c.middle))
            (e, change!), t = state_change(c, _adapter(v)), _integ(v).t
            SI.fork!(v.controller; edits = [e])
            _go!(c, v)
            _against(c, :fork_state, v, al; at = t, edit! = change!)
        end,
        :given_integrator => function (v)
            _go!(c, v, _at(c, c.middle))
            SI.checkpoint!(v.controller)
            _go!(c, v, _at(c, 1.75 * c.middle))
            SI.rewind!(v.controller)
            SI.fork!(v.controller)
            t = _integ(v).t
            _go!(c, v)
            _against(c, :given_integrator, v, al; at = c.compare === :noise ? t : nothing)
        end,
        :rewind => function (v)
            _go!(c, v, _at(c, c.middle))
            SI.checkpoint!(v.controller)
            t = _integ(v).t
            _go!(c, v, _at(c, 1.75 * c.middle))
            SI.rewind!(v.controller)
            Float64(_integ(v).t) ≈ Float64(t) || throw(LiveError("rewound to $(_integ(v).t) instead of $t"))
            _go!(c, v)
            _against(c, :rewind, v, al; at = c.compare === :noise ? t : nothing)
        end,
        :restart => function (v)
            _go!(c, v)
            SI.restart!(v.controller)
            _go!(c, v)
            _against(c, :restart, v, al; at = c.compare === :noise ? _span(c)[1] : nothing)
        end,
    ]
    for (op, f) in ops
        op in c.skip && continue
        v = nothing
        ran = emit(op) do
            v = op === :given_integrator ? inspect(c.alg === nothing ? init(c.prob(); c.kw()...) : init(c.prob(), c.alg(); c.kw()...)) : _open(c)
            f(v)
        end
        # the script is asked for only when the numbers of the page are right
        ran && emit(Symbol(op, "_script")) do
            _script(c, Symbol(op, "_script"), v, al)
        end
        v === nothing || close(v)
    end
    return nothing
end

function _shown(c::Case, op, a, us)
    worst = 0.0
    for d in _states(a)
        k = d.key isa Integer ? Int(d.key) : findfirst(isequal(d.key), SII.variable_symbols(a.sol))
        for i in unique(round.(Int, range(1, length(us); length = 5)))
            x = _vec(us[i])[k]
            worst = max(worst, abs(Float64(real(SI.evaluate_symbol(a, d, i))) - Float64(real(x))))
        end
    end
    return Outcome(c.name, op, worst <= 1.0e-12 ? :ok : :wrong, "", worst, "")
end
_drawn(c, op, v) = (s = SI.static_snapshot(v; formats = (:png,)); Outcome(c.name, op, :ok, "", NaN, ""))

# a saved solution: what is shown, whether solving again gives the run, an edited run and its script
function _saved_ops(c::Case, emit)
    sol = nothing
    emit(:solve) do
        sol = _solve(c.prob(), _alg(c.alg), c.kw())
        Outcome(c.name, :solve, :ok, "", NaN, "retcode $(sol.retcode)")
    end || return nothing
    view(s = sol; kw...) = inspect(c.prob(), s; kw...)
    emit(:saved) do
        v = view()
        try
            _shown(c, :saved, v.state.adapter, sol.u)
        finally
            close(v)
        end
    end
    emit(:saved_drawn) do
        v = view()
        try
            _drawn(c, :saved_drawn, v)
        finally
            close(v)
        end
    end
    v = nothing
    emit(:saved_script) do
        v = view()
        it = _item(v)
        m = run_script(export_item(v.state; plot = false), c.prob(); c.sys, options = c.kw())
        new = Base.invokelatest(getglobal, m, :sol)
        off = Base.invokelatest(distance, sol.t, sol.u, new; same = true)
        _verdict(c, :saved_script, it, off, 1.0e-9)
    end
    v === nothing || close(v)
    # with the options; without them, for a run that used the defaults; without them, for one that did not
    for op in (:again, :again_default, :again_guess)
        (op in c.skip || op === :again_guess && !haskey(c.kw(), :reltol)) && continue
        kw = op === :again ? (; solve_kwargs = c.kw()) : (;)
        used = op === :again_default ? _without(c.kw(), (:reltol, :abstol)) : c.kw()
        v = nothing
        o = nothing
        good = emit(op) do
            v = view(op === :again_default ? _solve(c.prob(), _alg(c.alg), used) : sol; kw...)
            a = v.state.adapter
            b = SI.baseline_check(a)
            b === nothing && throw(LiveError("the check was stopped"))
            b.status in (:identical, :close) || (op === :again ? throw(LiveError("options given, but: $(b.message)")) : throw(Refused(b.message)))
            av = SI.resolve_availability(a)
            av.ok || throw(Refused(av.reason))
            ch = parameter_change(c, a)
            o = SI.resolve_run(SI.plan_resolve(a, [ch.name => ch.value]))
            o.adapter === nothing && throw(LiveError(o.message))
            fresh = remake(c.prob(); p = ch.new(_p(c.prob())))
            # a model that computes its own start values needs nothing in addition
            extra = c.sys === nothing ? c.ref_kw : (;)
            ref = _solve(fresh, _alg(c.alg), merge(used, extra))
            # options that were only close promise no more than that
            same = b.status === :identical && op !== :again_guess
            _verdict(c, op, SI.resolved_item(:B, o), distance(o.adapter.sol.t, o.adapter.sol.u, ref; same, window = 5.0e-3), same ? 1.0e-7 : 5.0e-3; note = string(b.status))
        end
        good && emit(Symbol(op, "_script")) do
            it = SI.resolved_item(:B, o)
            io = IOBuffer()
            foreach(p -> println(io, "using ", p), SI.export_packages(it, it.adapter))
            SI.export_solve(io, it, it.adapter)
            new = Base.invokelatest(getglobal, run_script(String(take!(io)), c.prob(); c.sys, options = c.kw()), :sol)
            # such a script saves all states and says so
            idxs = get(c.kw(), :save_idxs, nothing)
            idxs === nothing || (new = TwoParts(new.t, [u[idxs] for u in new.u]))
            same = SI.baseline_check(v.state.adapter).status === :identical
            _verdict(c, Symbol(op, "_script"), it, Base.invokelatest(distance, o.adapter.sol.t, o.adapter.sol.u, new; same, window = 5.0e-3), same ? 1.0e-7 : 5.0e-3)
        end
        v === nothing || close(v)
    end
    return nothing
end
_p(prob) = prob isa SciMLBase.AbstractJumpProblem ? prob.prob.p : prob.p

# forks, rewinds and restarts of stochastic runs, against known mean and variance
function _moment_ops(c::Case, emit)
    m = c.moments
    v = _open(c)
    ctrl = v.controller
    _go!(c, v, _at(c, c.middle))
    point = SI.checkpoint!(ctrl)
    ch = parameter_change(c, _adapter(v))
    tf = _span(c)[2]
    score(zs) = (n = length(zs); μ = sum(zs) / n; s2 = sum(abs2, zs .- μ) / (n - 1); max(abs(μ) * sqrt(n), abs(s2 - 1) / sqrt(2 / n + 1.5 / n)))
    z(u, p, t) = ((μ, s2) = m.f(u, p, t, tf); (_vec(_integ(v).u)[1] - μ) / sqrt(s2))
    trial(op, start!) = emit(op) do
        zs = map(1:m.n) do _
            u, p, t = start!()
            _go!(c, v)
            z(u, p, t)
        end
        s = score(zs)
        Outcome(c.name, op, s < 4.5 ? :ok : :wrong, "", s, "largest z-score of mean and variance, $(m.n) runs")
    end
    first_u(u) = Float64(_vec(u)[1])
    forked(edits) = function ()
        SI.fork!(ctrl; point, edits)
        i = _integ(v)
        r = (first_u(i.u), deepcopy(i.p), i.t)
        length(v.state.items) > 3 && SI.remove_item!(v.state, v.state.items[2].id)
        r
    end
    trial(:moments_fork, forked(()))
    trial(:moments_fork_param, forked([ch.name => ch.value]))
    SI.steer!(ctrl, :A)
    trial(:moments_rewind, () -> (SI.rewind!(ctrl); i = _integ(v); (first_u(i.u), deepcopy(i.p), i.t)))
    trial(:moments_restart, () -> (SI.restart!(ctrl); i = _integ(v); (first_u(i.u), deepcopy(i.p), i.t)))
    close(v)
    return nothing
end

"""Run every check of a case. `each(outcome)` is called as soon as one is known."""
function run_case(c::Case; each = identity)
    out = Outcome[]
    push(o) = (push!(out, o); each(o); o)
    function emit(f, op)
        o = try
            Base.invokelatest(f)
        catch e
            e isa InterruptException && rethrow()
            e isa TaskFailedException && (e = e.task.exception)
            e isa NotApplicable ? Outcome(c.name, op, :na, "", NaN, "") :
                e isa Union{Refused, ArgumentError} ? Outcome(c.name, op, :refused, "", NaN, _line(e.msg)) :
                Outcome(c.name, op, :error, "", NaN, _line(sprint(showerror, e)) * _where(catch_backtrace()))
        end
        push(o)
        return o.status in (:ok, :labeled)
    end
    _saved_ops(c, emit)
    al = nothing
    if :live ∉ c.skip
        emit(:reference) do
            al = allowance(c)
            Outcome(c.name, :reference, :ok, "", al.accurate, "allowed distance")
        end || return out
        _live_ops(c, al, emit)
        emit(:live_drawn) do
            v = _open(c)
            try
                _go!(c, v, _at(c, c.middle))
                _drawn(c, :live_drawn, v)
            finally
                close(v)
            end
        end
    end
    c.moments === nothing || emit(() -> (_moment_ops(c, emit); Outcome(c.name, :moments, :ok, "", NaN, "")), :moments)
    return out
end
_line(s) = first(replace(s, r"\s+" => " "), 300)
function _where(bt)
    for f in stacktrace(bt)
        occursin("SciMLInspector/src", string(f.file)) && return " @ $(basename(string(f.file))):$(f.line)"
    end
    return ""
end

end
