# Solving a finished run again in the background (the `Resolver` in src/resolve/background.jl).
using Test
isdefined(@__MODULE__, :replay) || include(joinpath(@__DIR__, "resolve_tools.jl"))

# solves take about `seconds`, spread over many steps
slow_prob(seconds; steps = 200) = ODEProblem((du, u, p, t) -> (Libc.systemsleep(p[2]); du[1] = -p[1] * u[1]; nothing), [1.0], (0.0, 10.0), [1.0, seconds / 6steps])
slow_adapter(seconds) = saved(solve(remake(slow_prob(0.0)), Tsit5(); adaptive = false, dt = 0.05); prob = slow_prob(seconds), solve_kwargs = (; adaptive = false, dt = 0.05))
until(f; timeout = 30) = (t = time(); while !f() && time() - t < timeout; sleep(0.005); end; f())

@testset "Resolver: check, then the newest request" begin
    a = saved(solve(TestModels.lv_prob(), Tsit5()))
    got, seen = SI.ResolveOutcome[], Symbol[]
    r = SI.Resolver(a; parent = :C, on_result = o -> (@assert islocked(r.lock); push!(got, o)))
    SI.on(s -> push!(seen, s), r.status)
    @test !r.availability[].ok && r.status[] === :idle && isnan(r.duration[])
    @test_throws ArgumentError SI.request!(r, [:nope => 1.0])
    ids = [SI.request!(r, [:a => x]) for x in 1.6:0.1:2.0]
    @test ids == 1:5
    wait(r)
    @test seen == [:checking, :solving, :done]
    @test length(got) == 1 && got[1].plan.edits[1].new == 2.0 && got[1].plan.parent === :C
    @test r.availability[].ok && 0 < r.duration[] <= got[1].duration && SI.follows_drag(r)      # compilation does not count
    SI.request!(r, ())                                    # back to the original
    wait(r)
    @test got[2].adapter === a
    close(r)
    @test !isopen(r)
    @test_throws ArgumentError SI.request!(r, [:a => 1.0])

    r = SI.Resolver(saved(solve(decay_prob(), Tsit5(); callback = DiscreteCallback((u, t, i) -> t > 3, terminate!))))
    SI.request!(r, [P1 => 2.0])
    wait(r)
    @test r.status[] === :unavailable && occursin("solve_kwargs", r.message[]) && !r.availability[].ok
end

@testset "Resolver: outdated, cancelled and closed solves stop" begin
    a = slow_adapter(3.0)
    got = SI.ResolveOutcome[]
    r = SI.Resolver(a; on_result = o -> push!(got, o), patience = 0.05)
    SI.request!(r, [P1 => 2.0])
    @test until(() -> r.status[] === :solving)
    sleep(0.1)
    t = @elapsed begin
        SI.request!(r, [Symbol("p[2]") => 0.0])           # quick
        wait(r)
    end
    @test t < 1.5
    @test length(got) == 1 && got[1].status === :done && got[1].plan.edits[1].new == 0.0

    SI.request!(r, [P1 => 2.0])
    @test until(() -> r.status[] === :solving)
    SI.cancel!(r)
    t = @elapsed wait(r)
    @test t < 1 && r.status[] === :cancelled && got[end].status === :cancelled && got[end].adapter === nothing
    @test isopen(r)

    SI.request!(r, [P1 => 2.0])
    @test until(() -> r.status[] === :solving)
    n = length(got)
    close(r)
    t = @elapsed wait(r)
    @test t < 1 && length(got) == n                       # nothing arrives after closing

    r = SI.Resolver(a; on_result = o -> push!(got, o), time_limit = 0.2)
    SI.request!(r, [P1 => 2.0])
    wait(r)
    @test r.status[] === :timeout && occursin("time limit", r.message[]) && got[end].duration < 1.5
    close(r)
end

@testset "Resolver: results on the way while a slider is dragged" begin
    got = SI.ResolveOutcome[]
    r = SI.Resolver(slow_adapter(0.1); on_result = o -> push!(got, o), patience = 5.0)
    for x in 1.1:0.1:2.0
        SI.request!(r, [P1 => x])
        sleep(0.05)
    end
    wait(r)
    @test 2 <= length(got) < 10 && all(o -> o.status === :done, got)
    @test got[end].plan.edits[1].new == 2.0
    close(r)
end

@testset "Resolver: a listener that fails does not block later requests" begin
    fail = Ref(true)
    got = Ref(0)
    r = SI.Resolver(slow_adapter(0.0); on_result = o -> fail[] ? error("page") : (got[] += 1))
    @test_logs (:warn, r"hand over") (SI.request!(r, [P1 => 2.0]); wait(r); sleep(0.05))
    fail[] = false
    SI.request!(r, [P1 => 2.0])
    wait(r)
    @test got[] == 1
end

@testset "one Julia thread: the page still answers during a solve" begin
    code = """
        using SciMLInspector, OrdinaryDiffEqTsit5, SciMLBase
        const SI = SciMLInspector
        @assert Threads.nthreads(:default) == 1 && Threads.nthreads(:interactive) == 0
        f(du, u, p, t) = (du[1] = -p[1] * u[1]; nothing)
        prob = ODEProblem(f, [1.0], (0.0, 1.0e9), [1.0])
        sol = solve(remake(prob; tspan = (0.0, 1.0)), Tsit5())
        # the first solve of a session compiles, and still tells how long it took without that
        quick = SI.Resolver(SI.SolutionAdapter(sol))
        SI.request!(quick, [Symbol("p[1]") => 1.5])
        wait(quick)
        timed = quick.status[] === :done && quick.duration[] > 0
        a = SI.SolutionAdapter(sol; prob, resolving = SI.ResolveSettings((; save_everystep = false, maxiters = 10^10)))
        r = SI.Resolver(a)
        SI.request!(r, [Symbol("p[1]") => 1.5])
        # counted from the first answer: what is compiled before it takes long on a slow machine
        ticks, t0, began = 0, time(), 0.0
        while ticks <= 20 && time() - t0 < 120
            sleep(0.01)
            r.status[] in (:checking, :solving) || continue
            global ticks += 1
            ticks == 1 && (global began = time())
        end
        waited = time() - began
        busy = SI.is_busy(r)
        SI.cancel!(r)
        t = @elapsed wait(r)
        print("timed=", timed, " ticks=", ticks > 20 && waited < 10, " busy=", busy, " stopped=", t < 1 && r.status[] === :cancelled)
    """
    cmd = `$(Base.julia_cmd()) --startup-file=no --threads=1,0 --project=$(dirname(Base.active_project())) -e $code`
    @test read(cmd, String) == "timed=true ticks=true busy=true stopped=true"
end
