# MemoEnsemble / SlateRegionEnsemble: content-addressed member memoization (DESIGN.md §5.5).
using Test
using SciMLInspector
using SciMLBase: SciMLBase, solve, EnsembleProblem, EnsembleSerial, EnsembleThreads, ODEProblem, remake
using OrdinaryDiffEqTsit5: Tsit5
using StochasticDiffEq: SOSRI
using Logging: Logging, AbstractLogger, LogLevel, with_logger
const SI = SciMLInspector
using .TestModels

struct ProgressCapture <: AbstractLogger
    records::Vector{Float64}
end
Logging.min_enabled_level(::ProgressCapture) = LogLevel(-1)
Logging.shouldlog(::ProgressCapture, args...) = true
Logging.catch_exceptions(::ProgressCapture) = false
function Logging.handle_message(l::ProgressCapture, level, msg, mod, group, id, file, line; kwargs...)
    haskey(kwargs, :progress) && push!(l.records, Float64(kwargs[:progress]))
    return nothing
end

memo_alg(dir; kw...) = MemoEnsemble(; store = SI.DirMemoStore(dir), kw...)

@testset "deterministic sweep: misses, then hits with identical results" begin
    mktempdir() do dir
        ep = TestModels.lv_sweep_ensprob()
        ref = solve(ep, Tsit5(), EnsembleSerial(); trajectories = 12, saveat = 0.1)
        a = memo_alg(dir)
        e1 = solve(ep, Tsit5(), a; trajectories = 12, saveat = 0.1)
        @test SI.memo_stats(a) == (; hits = 0, misses = 12, uncacheable = 0)
        e2 = solve(ep, Tsit5(), a; trajectories = 12, saveat = 0.1)
        @test SI.memo_stats(a) == (; hits = 12, misses = 12, uncacheable = 0)
        for i in 1:12
            @test e1.u[i].t == ref.u[i].t
            @test e1.u[i].u == ref.u[i].u
            @test e2.u[i].t == ref.u[i].t
            @test e2.u[i].u == ref.u[i].u
            @test e2.u[i].retcode == ref.u[i].retcode
            @test e2.u[i].prob.p == ref.u[i].prob.p
        end
        # a rebuilt member still supports symbolic indexing and the inspector
        @test e2.u[3][:x] == ref.u[3][:x]
        v = inspect(ep, e2)
        @test SI.member_count(v.state.adapter) == 12
        @test length(v.state.adapter.axes) == 2
        close(v)
        # the key covers solve keywords and the salt
        e3 = solve(ep, Tsit5(), a; trajectories = 12, saveat = 0.2)
        @test SI.memo_stats(a).misses == 24
        b = memo_alg(dir; salt = "model v2")
        solve(ep, Tsit5(), b; trajectories = 12, saveat = 0.1)
        @test SI.memo_stats(b) == (; hits = 0, misses = 12, uncacheable = 0)
        # threaded inner algorithm reads the same store
        c = MemoEnsemble(EnsembleThreads(); store = SI.DirMemoStore(dir))
        e4 = solve(ep, Tsit5(), c; trajectories = 12, saveat = 0.1)
        @test SI.memo_stats(c).hits == 12
        @test all(e4.u[i].u == ref.u[i].u for i in 1:12)
    end
end

@testset "different models with identical u0/p/tspan never share a key" begin
    mktempdir() do dir
        growth(du, u, p, t) = (du[1] = p[1] * u[1]; nothing)
        decay(du, u, p, t) = (du[1] = -p[1] * u[1]; nothing)
        mk(f) = EnsembleProblem(ODEProblem(f, [1.0], (0.0, 1.0), [0.5]); prob_func = (q, ctx) -> remake(q; p = [0.5 * ctx.sim_id]))
        a = memo_alg(dir)
        g = solve(mk(growth), Tsit5(), a; trajectories = 2)
        d = solve(mk(decay), Tsit5(), a; trajectories = 2)
        @test SI.memo_stats(a) == (; hits = 0, misses = 4, uncacheable = 0)
        @test d.u[1].u[end][1] < 1 < g.u[1].u[end][1]
        # closures: same code, different captured rate
        rate(k) = (du, u, p, t) -> (du[1] = -k * u[1]; nothing)
        c1 = solve(mk(rate(1.0)), Tsit5(), a; trajectories = 2)
        c2 = solve(mk(rate(3.0)), Tsit5(), a; trajectories = 2)
        @test SI.memo_stats(a).misses == 8
        @test c2.u[1].u[end][1] < c1.u[1].u[end][1]
        # the same closure value hits
        solve(mk(rate(3.0)), Tsit5(), a; trajectories = 2)
        @test SI.memo_stats(a).hits == 2
    end
end

@testset "notebook-style redefinition: edited code and globals invalidate, identical code hits" begin
    mktempdir() do dir
        nb = Module(:FakeNotebook)       # a notebook/script module, not a package
        Core.eval(nb, :(using SciMLBase: ODEProblem, EnsembleProblem, remake))
        Core.eval(nb, :(rate(u) = 0.5 * u))
        Core.eval(nb, :(g_k = 1.0))
        Core.eval(nb, :(f!(du, u, p, t) = (du[1] = g_k * rate(u[1]); nothing)))
        mkprob() = Base.invokelatest(Core.eval, nb, :(EnsembleProblem(ODEProblem(f!, [1.0], (0.0, 1.0)); prob_func = (q, ctx) -> remake(q; u0 = [Float64(ctx.sim_id)]))))
        a = memo_alg(dir)
        run() = Base.invokelatest(solve, mkprob(), Tsit5(), a; trajectories = 2)
        final(e) = e.u[1].u[end][1]

        e0 = run()
        @test SI.memo_stats(a).misses == 2
        @test final(e0) ≈ exp(0.5) rtol = 1e-4
        # re-evaluating identical source (a notebook re-run) still hits
        Core.eval(nb, :(f!(du, u, p, t) = (du[1] = g_k * rate(u[1]); nothing)))
        run()
        @test SI.memo_stats(a).hits == 2
        # editing the right-hand side body
        Core.eval(nb, :(f!(du, u, p, t) = (du[1] = -g_k * rate(u[1]); nothing)))
        e1 = run()
        @test SI.memo_stats(a).misses == 4
        @test final(e1) ≈ exp(-0.5) rtol = 1e-4
        # editing a helper it calls
        Core.eval(nb, :(rate(u) = 2.0 * u))
        e2 = run()
        @test SI.memo_stats(a).misses == 6
        @test final(e2) ≈ exp(-2.0) rtol = 1e-4
        # changing a global it reads
        Core.eval(nb, :(g_k = 3.0))
        e3 = run()
        @test SI.memo_stats(a).misses == 8
        @test final(e3) ≈ exp(-6.0) rtol = 1e-3
        @test SI.memo_stats(a).hits == 2
        # fingerprints exist for user code and are empty for package code
        @test !isempty(SI.code_fingerprint(Base.invokelatest(getglobal, nb, :f!)))
        @test isempty(SI.code_fingerprint(sin))
    end
end

@testset "output_func summaries and failed members" begin
    mktempdir() do dir
        ep = TestModels.lv_summary_ensprob()
        a = memo_alg(dir)
        r1 = solve(ep, Tsit5(), a; trajectories = 12)
        r2 = solve(ep, Tsit5(), a; trajectories = 12)
        @test SI.memo_stats(a).hits == 12
        @test r1.u == r2.u
        # a failing member is stored with its retcode
        blow(du, u, p, t) = (du[1] = u[1]^2; nothing)
        bp = EnsembleProblem(ODEProblem(blow, [1.0], (0.0, 2.0)); prob_func = (p, ctx) -> remake(p; u0 = [ctx.sim_id / 2]))
        f1 = Logging.with_logger(Logging.NullLogger()) do
            solve(bp, Tsit5(), a; trajectories = 3)
        end
        f2 = solve(bp, Tsit5(), a; trajectories = 3)
        @test [s.retcode for s in f1.u] == [s.retcode for s in f2.u]
        @test !all(SciMLBase.successful_retcode(s.retcode) for s in f2.u)
    end
end

@testset "stochastic members: cached only with an explicit seed" begin
    mktempdir() do dir
        seeded = EnsembleProblem(TestModels.sde_prob(); prob_func = TestModels.sde_rep_prob_func)
        a = memo_alg(dir)
        s1 = solve(seeded, SOSRI(), a; trajectories = 12, saveat = 0.05)
        s2 = solve(seeded, SOSRI(), a; trajectories = 12, saveat = 0.05)
        @test SI.memo_stats(a) == (; hits = 12, misses = 12, uncacheable = 0)
        @test all(s1.u[i].u == s2.u[i].u for i in 1:12)
        unseeded = EnsembleProblem(TestModels.sde_prob())
        b = memo_alg(dir)
        solve(unseeded, SOSRI(), b; trajectories = 3, saveat = 0.05)
        @test SI.memo_stats(b) == (; hits = 0, misses = 0, uncacheable = 3)
    end
end

@testset "progress records and SlateRegionEnsemble namespace" begin
    mktempdir() do dir
        ep = TestModels.lv_sweep_ensprob()
        cap = ProgressCapture(Float64[])
        a = memo_alg(dir)
        with_logger(cap) do
            solve(ep, Tsit5(), a; trajectories = 12, saveat = 0.1, progress_aggregate = false)
        end
        @test !isempty(cap.records)
        @test last(cap.records) == 1.0
        @test issorted(cap.records)

        withenv("SCIML_INSPECTOR_MEMO_DIR" => dir) do
            r0 = SlateRegionEnsemble()
            @test r0.namespace == ""
            r1 = task_local_storage(:slate_ctx, (; notebook = "nb1", region = :gpu)) do
                SlateRegionEnsemble()
            end
            @test r1.namespace == "nb1/gpu"
            @test r1.store.root == dir
            solve(ep, Tsit5(), r1; trajectories = 12, saveat = 0.1)
            # a different notebook does not share entries
            @test SI.memo_stats(r1).misses == 12
            r2 = task_local_storage(:slate_ctx, (; notebook = "nb2", region = :gpu)) do
                SlateRegionEnsemble()
            end
            solve(ep, Tsit5(), r2; trajectories = 12, saveat = 0.1)
            @test SI.memo_stats(r2).misses == 12
        end
    end
    @test_throws ArgumentError MemoEnsemble(SciMLBase.EnsembleDistributed())
end
