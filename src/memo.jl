# Content-addressed memoization of ensemble members (DESIGN.md §5.5, Milestone 3).
#
# `MemoEnsemble` wraps `EnsembleSerial` / `EnsembleThreads`: every member problem produced by
# `prob_func` is keyed by a SHA-256 digest of (u0, p, tspan, seed, solver, solve kwargs, salt,
# namespace). A stored member is rebuilt with `build_solution` on the live problem, so model
# functions are never serialized; only saved times, states, and the retcode are stored.
#
# Limits, stated where users will see them (docstrings + README):
# - the key covers the lowered code of user-defined model functions and their callees (depth 4)
#   and the globals they read, but not package code beyond the solver package version, nor
#   mutable state reached other than through a global binding. `salt` covers the rest.
# - stochastic members are cached only when their problem carries an explicit nonzero `seed`.
# - rebuilt members interpolate linearly between saved points (no dense interpolant).

const MEMO_FORMAT = 2
const _FP_LOCK = ReentrantLock()
const _MEMO_DROP_KWARGS = (:progress, :progress_name, :progress_id, :worker_id)

"""
    DirMemoStore(root)

Directory-backed content-addressed store: one serialized entry per key under
`root/<key[1:2]>/<key>.jls`, written atomically (temporary file + rename). Safe for concurrent
writers of the same key: identical keys hold identical content.
"""
struct DirMemoStore
    root::String
end

default_memo_root() = get(ENV, "SCIML_INSPECTOR_MEMO_DIR", joinpath(homedir(), ".cache", "sciml_inspector", "memo"))

_memo_path(s::DirMemoStore, key::AbstractString) = joinpath(s.root, key[1:2], key * ".jls")

function memo_get(s::DirMemoStore, key::AbstractString)
    path = _memo_path(s, key)
    isfile(path) || return nothing
    # truncated or from an incompatible Julia version: a miss
    return attempt(() -> open(Serialization.deserialize, path), nothing, "reading a stored run")
end

function memo_put!(s::DirMemoStore, key::AbstractString, value)
    path = _memo_path(s, key)
    mkpath(dirname(path))
    tmp = path * ".tmp." * string(getpid()) * "." * string(objectid(current_task()); base = 16)
    open(io -> Serialization.serialize(io, value), tmp, "w")
    mv(tmp, path; force = true)
    return nothing
end

memo_has(s::DirMemoStore, key::AbstractString) = isfile(_memo_path(s, key))

mutable struct MemoStats
    hits::Int
    misses::Int
    uncacheable::Int
    lock::ReentrantLock
end
MemoStats() = MemoStats(0, 0, 0, ReentrantLock())

"""
    MemoEnsemble(inner = EnsembleSerial(); store = DirMemoStore(default_memo_root()),
                 salt = "", namespace = "", progress = true)

An `EnsembleAlgorithm` that memoizes each member solve in a content-addressed `store`.
Use it like any ensemble algorithm: `solve(ensprob, Tsit5(), MemoEnsemble(); trajectories)`.

The key covers the model function: for functions defined outside packages, their lowered code,
the code of the user-defined functions they call (4 levels), and the current values of the
globals they read; ModelingToolkit-generated functions by their generated body. It also covers
`u0`, `p`, `tspan`, the member seed, the solver and its package version, and the solve keywords.
Not covered: changes inside package code other than the solver version. Change `salt` for those.
Stochastic members are cached only when their problem has an explicit nonzero `seed`.
Rebuilt members carry saved points only (linear interpolation between them).
`memo_stats(alg)` reports hits, misses, and uncacheable members of the last solve.
"""
struct MemoEnsemble{A <: SciMLBase.BasicEnsembleAlgorithm, S} <: SciMLBase.BasicEnsembleAlgorithm
    inner::A
    store::S
    salt::String
    namespace::String
    progress::Bool
    stats::MemoStats
end

function MemoEnsemble(
        inner::SciMLBase.BasicEnsembleAlgorithm = SciMLBase.EnsembleSerial();
        store = DirMemoStore(default_memo_root()), salt::AbstractString = "",
        namespace::AbstractString = "", progress::Bool = true,
    )
    inner isa Union{SciMLBase.EnsembleSerial, SciMLBase.EnsembleThreads} ||
        throw(ArgumentError("MemoEnsemble wraps EnsembleSerial() or EnsembleThreads(), got $(typeof(inner))"))
    return MemoEnsemble(inner, store, String(salt), String(namespace), progress, MemoStats())
end

"""
    memo_stats(alg::MemoEnsemble) -> NamedTuple

`(; hits, misses, uncacheable)` counts accumulated by `alg` (reset with `reset_memo_stats!`).
"""
memo_stats(a::MemoEnsemble) = lock(() -> (; hits = a.stats.hits, misses = a.stats.misses, uncacheable = a.stats.uncacheable), a.stats.lock)
"""
    reset_memo_stats!(alg::MemoEnsemble) -> alg

Set the counts of [`memo_stats`](@ref) to zero.
"""
reset_memo_stats!(a::MemoEnsemble) = lock(a.stats.lock) do
    a.stats.hits = a.stats.misses = a.stats.uncacheable = 0
    a
end

function _bump!(a::MemoEnsemble, field::Symbol)
    lock(a.stats.lock) do
        setfield!(a.stats, field, getfield(a.stats, field) + 1)
    end
    return nothing
end

_member_seed(p) = hasproperty(p, :seed) ? getproperty(p, :seed) : nothing

function _is_stochastic(p)
    return p isa Union{SciMLBase.AbstractRODEProblem, SciMLBase.AbstractSDDEProblem, SciMLBase.AbstractJumpProblem}
end

# Members whose result is not a function of the key are never cached.
function _cacheable(p)
    p isa SciMLBase.AbstractDEProblem || return false
    p isa SciMLBase.AbstractJumpProblem && return false
    if _is_stochastic(p)
        s = _member_seed(p)
        return s isa Integer && s != 0
    end
    return true
end

function _digest(x)
    io = IOBuffer()
    Serialization.serialize(io, x)
    return bytes2hex(SHA.sha256(take!(io)))
end

_unwrap_fn(f) = f === nothing ? nothing : SciMLBase.unwrapped_f(f)

# --- code fingerprints ---------------------------------------------------------------------
#
# Redefining a function in a notebook keeps its name and type, so a reference-only key would
# return stale members. For functions defined outside packages (Main, notebook and script
# modules) the key therefore covers their lowered code, the lowered code of every such function
# they call (up to `_FP_MAX_DEPTH` levels), and the current value of every non-function global
# they read. Module names are dropped, so a restarted notebook can still hit. Package code is
# covered by the package versions of the solver instead.

const _FP_MAX_DEPTH = 4

function _is_user_module(m::Module)
    Base.moduleroot(m) in (Base, Core) && return false
    return pkgdir(m) === nothing
end

_canon(x::GlobalRef) = Symbol("⟨", x.name, "⟩")
_canon(x::Expr) = Expr(x.head, map(_canon, x.args)...)
_canon(x::QuoteNode) = QuoteNode(_canon(x.value))
_canon(x) = x

function _walk_globals(f, x)
    if x isa GlobalRef
        f(x)
    elseif x isa Expr
        foreach(a -> _walk_globals(f, a), x.args)
    elseif x isa QuoteNode
        _walk_globals(f, x.value)
    end
    return nothing
end

function _fingerprint!(io::IO, f, seen::Set{Any}, depth::Int)
    depth > _FP_MAX_DEPTH && return nothing
    T = typeof(f)
    T in seen && return nothing
    push!(seen, T)
    _is_user_module(parentmodule(T)) || return nothing
    cis = Base.code_lowered(f)
    println(io, "fn ", nameof(T), " methods=", length(cis))
    for ci in cis
        for st in ci.code
            st isa LineNumberNode && continue
            println(io, _canon(st))
            _walk_globals(st) do r
                # latest world: the notebook may have (re)defined the binding after this task began
                Base.invokelatest(isdefinedglobal, r.mod, r.name) || return println(io, "  ", r.name, " = <undefined>")
                v = Base.invokelatest(getglobal, r.mod, r.name)
                v isa Union{Module, Type} && return nothing
                if v isa Function || _is_user_module(parentmodule(typeof(v))) && !isempty(methods(v))
                    _fingerprint!(io, v, seen, depth + 1)
                elseif !(v isa Function)
                    println(io, "  ", r.name, " = ", _digest(v))
                end
                nothing
            end
        end
    end
    return nothing
end

"""
    code_fingerprint(f) -> String

SHA-256 over the lowered code of `f` and of the user-defined functions it calls, plus the values
of the non-function globals they read. Empty for functions defined in packages.
"""
function code_fingerprint(f)
    f === nothing && return ""
    io = IOBuffer()
    _fingerprint!(io, f, Set{Any}(), 0)
    b = take!(io)
    return isempty(b) ? "" : bytes2hex(SHA.sha256(b))
end

function _pkg_versions(alg)
    alg === nothing && return ""
    m = Base.moduleroot(parentmodule(typeof(alg)))
    v = pkgversion(m)
    return string(nameof(m), "@", v === nothing ? "?" : v)
end

# The model's identity: the right-hand side (and SDE noise) function objects, unwrapped from
# FunctionWrappers. A named function serializes as a module-qualified reference, a closure with
# its captured values, and a ModelingToolkit RuntimeGeneratedFunction with its body; user-defined
# functions also contribute their code fingerprint (see above).
function _model_identity(p, fpcache)
    f = hasproperty(p, :f) ? p.f : nothing
    rhs = f !== nothing && hasproperty(f, :f) ? _unwrap_fn(f.f) : f
    noise = f !== nothing && hasproperty(f, :g) ? _unwrap_fn(f.g) : nothing
    mm = f !== nothing && hasproperty(f, :mass_matrix) ? f.mass_matrix : nothing
    pkw = hasproperty(p, :kwargs) ? sort!([k => v for (k, v) in pairs(p.kwargs)]; by = first) : nothing
    fp = get!(fpcache, objectid(f)) do
        (code_fingerprint(rhs), code_fingerprint(noise))
    end
    return (string(typeof(rhs)), rhs, noise, fp, mm, pkw)
end

function memo_key(a::MemoEnsemble, p, alg, kwargs, fpcache = Dict{UInt, Any}())
    kw = sort!([k => v for (k, v) in pairs(kwargs) if !(k in _MEMO_DROP_KWARGS)]; by = first)
    parts = (
        MEMO_FORMAT, a.namespace, a.salt, string(nameof(typeof(p))), _model_identity(p, fpcache),
        p.u0, p.p, p.tspan, _member_seed(p), alg, _pkg_versions(alg), kw,
    )
    return _digest(parts)
end

function _store_entry(sol)
    sol isa SciMLBase.AbstractTimeseriesSolution || return nothing
    return (; format = MEMO_FORMAT, t = collect(sol.t), u = collect(sol.u), retcode = Symbol(sol.retcode))
end

function _rebuild(p, alg, e)
    rc = getproperty(SciMLBase.ReturnCode, e.retcode)
    return SciMLBase.build_solution(p, alg, e.t, e.u; retcode = rc, calculate_error = false)
end

# One member with memoization; mirrors SciMLBase's `batch_func` (context, rng, rerun loop).
function _memo_member(a::MemoEnsemble, i, prob, alg, rng_state, fpcache; worker_id = 0, kwargs...)
    (; sim_seeds, _solve_rng_mode, rng_func, master_rng) = rng_state
    sim_seed = sim_seeds === nothing ? nothing : sim_seeds[i]
    iter = 1
    ctx0 = SciMLBase.EnsembleContext(i, iter, worker_id, sim_seed, nothing, master_rng)
    sim_rng = rng_func(ctx0)
    ctx = SciMLBase.EnsembleContext(i, iter, worker_id, sim_seed, sim_rng, master_rng)
    while true
        base = prob.safetycopy ? deepcopy(prob.prob) : prob.prob
        newp = prob.prob_func(base, ctx)
        sol = nothing
        key = nothing
        # a solver-level rng seeded from `sim_seed` makes stochastic members key-independent
        if _cacheable(newp) && !(sim_seed !== nothing && _is_stochastic(newp))
            key = attempt(() -> lock(() -> memo_key(a, newp, alg, kwargs, fpcache), _FP_LOCK), nothing, "the key of a stored run")
        end
        if key !== nothing
            e = memo_get(a.store, key)
            if e !== nothing && get(e, :format, 0) == MEMO_FORMAT
                sol = attempt(() -> _rebuild(newp, alg, e), nothing, "rebuilding a stored run")
                sol === nothing || _bump!(a, :hits)
            end
        else
            _bump!(a, :uncacheable)
        end
        if sol === nothing
            sol = SciMLBase._invoke_solve(_solve_rng_mode, newp, alg, sim_rng, sim_seed; kwargs...)
            if key !== nothing
                _bump!(a, :misses)
                e = _store_entry(sol)
                e === nothing || memo_put!(a.store, key, e)
            end
        end
        x = prob.output_func(sol, ctx)
        x isa Tuple || return x
        x[2] || return x[1]
        iter += 1
        ctx = SciMLBase.EnsembleContext(i, iter, worker_id, sim_seed, sim_rng, master_rng)
    end
end

function _memo_progress(a::MemoEnsemble, done, n)
    a.progress || return nothing
    s = memo_stats(a)
    emit_progress("Ensemble $done/$n ($(s.hits) cached)", done / n; id = :sciml_inspector_memo)
    return nothing
end

function SciMLBase.solve_batch(
        prob, alg, a::MemoEnsemble, II, pmap_batch_size, rng_state; worker_id = 0, kwargs...
    )
    n = length(II)
    out = Vector{Any}(undef, n)
    fpcache = Dict{UInt, Any}()      # code fingerprints, once per model function per batch
    done = Threads.Atomic{Int}(0)
    run_one!(k) = begin
        out[k] = _memo_member(a, II[k], prob, alg, rng_state, fpcache; worker_id, kwargs...)
        d = Threads.atomic_add!(done, 1) + 1
        (d == n || d % max(1, n ÷ 50) == 0) && _memo_progress(a, d, n)
    end
    if a.inner isa SciMLBase.EnsembleThreads
        Threads.@threads for k in 1:n
            run_one!(k)
        end
    else
        for k in 1:n
            run_one!(k)
        end
    end
    return SciMLBase.tighten_container_eltype(out)
end

"""
    SlateRegionEnsemble(inner = EnsembleSerial(); store, salt = "", progress = true)

`MemoEnsemble` namespaced by the host notebook and region (`task_local_storage(:slate_ctx)`
`notebook` and `region` fields; empty outside a host cell), so parameter sweeps survive
notebook restarts and skip members already solved. It runs in the process evaluating the cell,
which inside KaimonSlate is the cell's region worker. The store is this package's
`DirMemoStore` (`SCIML_INSPECTOR_MEMO_DIR`), not KaimonSlate's internal MemoStore, which
`SlateExtensionsBase` does not expose.
"""
function SlateRegionEnsemble(inner::SciMLBase.BasicEnsembleAlgorithm = SciMLBase.EnsembleSerial(); kwargs...)
    ctx = slate_context()
    nb = string(something(_ctx_get(ctx, :notebook, ""), ""))
    rg = string(something(_ctx_get(ctx, :region, ""), ""))
    return MemoEnsemble(inner; namespace = isempty(nb) && isempty(rg) ? "" : "$nb/$rg", kwargs...)
end
