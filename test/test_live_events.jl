# Live runs whose solver keeps something besides time, state and parameters: the event a step ended on, the data of
# callbacks, the rates of a jump problem, and the options of an integrator made elsewhere.
using Test, SciMLInspector
using SciMLBase, CommonSolve
using OrdinaryDiffEqTsit5: Tsit5
using StochasticDiffEq: SOSRI
using JumpProcesses: JumpProblem, ConstantRateJump, MassActionJump, Direct, SortingDirect, SSAStepper, VariableRateJump
using Random: Xoshiro
isdefined(@__MODULE__, :TestModels) || include("models.jl")
isdefined(@__MODULE__, :run_script) || include("export_sandbox.jl")

const SI = SciMLInspector
const LE_P1 = Symbol("p[1]")
le_integ(ctrl) = SI.active_integ(ctrl)
function le_until!(ctrl, t; most = 100_000)
    while le_integ(ctrl).t < t && !SI.integrator_finished(le_integ(ctrl)) && (most -= 1) > 0
        step!(ctrl, 1)
    end
    return le_integ(ctrl)
end
le_item(v) = SI.active_item(v.state)
le_claim(v) = SI.item_faithfulness(le_item(v))
le_script(v, prob; options = (;)) = Base.invokelatest(Core.eval, run_script(export_item(v.state; plot = false), prob; options), :sol)

le_ball(h, g, e) = ODEProblem(
    (du, u, p, t) -> (du[1] = u[2]; du[2] = -p[1]; nothing), [h, 0.0], (0.0, 20.0), [g];
    callback = ContinuousCallback((u, t, i) -> u[1], i -> (i.u[2] = -e * i.u[2]))
)

@testset "a run continued at an event does not have the event again" begin
    rng, wrong = Xoshiro(1), Dict(:fork => 0, :rewind => 0, :script => 0)
    for _ in 1:20
        h, g, e = 0.5 + rand(rng), 5 + 10rand(rng), 0.6 + 0.3rand(rng)
        tol = rand(rng, (1.0e-3, 1.0e-6, 1.0e-9))
        v = inspect(le_ball(h, g, e), Tsit5(); init_kwargs = (; reltol = tol, abstol = tol))
        ctrl = v.controller
        hits = rand(rng, 1:4)
        while hits > 0
            step!(ctrl, 1)
            hits -= abs(le_integ(ctrl).u[1]) < 1.0e-10 && le_integ(ctrl).t > 0.05
        end
        t0, v0 = le_integ(ctrl).t, le_integ(ctrl).u[2]
        flight = 2v0 / g
        tq = t0 + flight * (1 + 0.5e)               # half way through the flight after the next impact
        s = tq - t0 - flight
        exact = e * v0 * s - g * s^2 / 2
        off(x) = abs(x - exact) > 0.02
        point = SI.checkpoint!(ctrl)
        SI.fork!(ctrl; point)
        wrong[:fork] += off(le_until!(ctrl, tq)(tq)[1])
        @test le_claim(v).level === SI.Exact
        wrong[:script] += off(le_script(v, le_ball(h, g, e))(tq)[1])
        SI.steer!(ctrl, :A)
        le_until!(ctrl, tq)
        SI.rewind!(ctrl)
        wrong[:rewind] += off(le_until!(ctrl, tq)(tq)[1])
        close(v)
    end
    @test wrong == Dict(:fork => 0, :rewind => 0, :script => 0)
end

@testset "an event that changes a parameter fires once" begin
    for r in 0.5:0.1:1.4, tol in (1.0e-3, 1.0e-6)
        prob = ODEProblem(
            (du, u, p, t) -> (du[1] = p[1] * u[1]; nothing), [0.1], (0.0, 6.0), [r];
            callback = ContinuousCallback((u, t, i) -> u[1] - 1.0, i -> (i.p[1] *= 0.5))
        )
        v = inspect(prob, Tsit5(); init_kwargs = (; reltol = tol, abstol = tol))
        ctrl = v.controller
        while le_integ(ctrl).p[1] == r && !SI.integrator_finished(le_integ(ctrl))
            step!(ctrl, 1)
        end
        SI.integrator_finished(le_integ(ctrl)) && (close(v); continue)
        SI.fork!(ctrl)
        @test le_until!(ctrl, 6.0).p[1] == r / 2
        sol = le_script(v, prob)
        @test sol.prob.p[1] ≈ r / 2
        @test sol.u[end] ≈ le_integ(ctrl).u rtol = 1.0e-6
        close(v)
    end
end

# A solver whose integrator keeps the last event in fields of other names.
struct LeOtherNames <: SciMLBase.AbstractODEAlgorithm end
struct LeOtherIntegrator{I} <: SciMLBase.AbstractODEIntegrator{LeOtherNames, true, Vector{Float64}, Float64}
    inner::I
end
const LE_HIDDEN = (:event_last_time, :vector_event_last_time, :last_event_error, :callback_cache)
le_inner(i) = getfield(i, :inner)
Base.propertynames(i::LeOtherIntegrator) = filter(k -> !(k in LE_HIDDEN), propertynames(le_inner(i)))
Base.getproperty(i::LeOtherIntegrator, k::Symbol) = k in LE_HIDDEN ? error("no field $k") : getproperty(le_inner(i), k)
Base.setproperty!(i::LeOtherIntegrator, k::Symbol, x) = k in LE_HIDDEN ? error("no field $k") : setproperty!(le_inner(i), k, x)
(i::LeOtherIntegrator)(args...; kw...) = le_inner(i)(args...; kw...)
CommonSolve.init(prob::ODEProblem, ::LeOtherNames; kw...) = LeOtherIntegrator(init(prob, Tsit5(); kw...))
CommonSolve.step!(i::LeOtherIntegrator) = step!(le_inner(i))
SciMLBase.derivative_discontinuity!(i::LeOtherIntegrator, x::Bool) = SciMLBase.derivative_discontinuity!(le_inner(i), x)
SciMLBase.add_tstop!(i::LeOtherIntegrator, t) = SciMLBase.add_tstop!(le_inner(i), t)

@testset "a solver that does not tell its last event: not Exact" begin
    halve = i -> (i.p[1] *= 0.5)
    scalar = ContinuousCallback((u, t, i) -> u[1] - 1.0, halve)
    vector = VectorContinuousCallback((out, u, t, i) -> (out[1] = u[1] - 1.0; nothing), (i, k) -> halve(i), 1)
    for (callback, told) in ((scalar, false), (vector, false), (nothing, true), (DiscreteCallback((u, t, i) -> false, halve), true))
        prob = ODEProblem((du, u, p, t) -> (du[1] = p[1] * u[1]; nothing), [0.1], (0.0, 6.0), [1.0]; callback)
        v = inspect(prob, LeOtherNames())
        ctrl = v.controller
        says(c) = any(x -> occursin("does not tell whether an event", x), c.caveats)
        @test !says(le_claim(v)) && le_claim(v).level === SI.Exact          # from its beginning, a script repeats it
        SI.checkpoint!(ctrl)
        while le_integ(ctrl).t < 3 && le_integ(ctrl).p[1] == 1
            step!(ctrl, 1)
        end
        SI.fork!(ctrl)
        @test says(le_claim(v)) == !told
        @test (le_claim(v).level === SI.Exact) == told
        SI.steer!(ctrl, :A)
        SI.rewind!(ctrl)                                                    # to the start, where there was no event
        @test !says(le_claim(v))
        step!(ctrl, 2)
        w = inspect(le_integ(ctrl))                                         # an integrator that is on its way
        @test says(le_claim(w)) == !told
        foreach(close, (v, w))
    end
    # the usual solvers do tell
    for callback in (scalar, vector), alg in (Tsit5(), SOSRI())
        prob = alg isa Tsit5 ? ODEProblem((du, u, p, t) -> (du .= u), [0.1], (0.0, 6.0)) : SDEProblem((du, u, p, t) -> (du .= u), (du, u, p, t) -> (du .= 0.1), [0.1], (0.0, 6.0))
        @test SI._tells_events(init(prob, alg; callback))
    end
end

# Conditions that reach zero together: with different scales, solvers find the event again (OrdinaryDiffEq.jl issue 5497). When a
# solver does not do that any more, `defect` is `false` and only the absence of warnings is checked.
@testset "events that are found again" begin
    line!(du, u, p, t) = (du[1] = 1.0; nothing)
    ball!(du, u, p, t) = (du[1] = u[2]; du[2] = -9.8; nothing)
    bounce!(i, k...) = (i.u[2] *= -0.8; nothing)
    both(level, s, affect!; kw...) = VectorContinuousCallback((out, u, t, i) -> (out[1] = u[1] - level; out[2] = s * (u[1] - level); nothing), affect!, 2; kw...)
    right = SciMLBase.RightRootFind
    says(a) = any(d -> d.label == "events" && d.level === :warn, SI.sciml_diagnostics(a, 1))
    for (f!, u0, T, level, affect!, s, kw, hits) in (
            (line!, [0.0], 1.0, 0.5, (i, k) -> nothing, 1, (;), 1), (line!, [0.0], 1.0, 0.5, (i, k) -> nothing, 10, (;), 1),
            (line!, [0.0], 1.0, 0.5, (i, k) -> nothing, 100, (;), 1), (ball!, [1.0, 0.0], 3.2, 0.0, bounce!, 1, (; rootfind = right), 7),
            (ball!, [1.0, 0.0], 3.2, 0.0, bounce!, 10, (; rootfind = right), 7), (ball!, [1.0, 0.0], 3.2, 0.0, bounce!, 10, (;), 7),
        )
        n = Ref(0)
        counted!(i, k) = (n[] += 1; affect!(i, k))
        prob = ODEProblem(f!, u0, (0.0, T); callback = both(level, s, counted!; kw...))
        sol = solve(prob, Tsit5(); maxiters = 2000)
        defect = n[] != hits
        s == 1 && @test !defect
        @test says(SI.SolutionAdapter(sol)) == defect
        v = inspect(prob, Tsit5(); init_kwargs = (; maxiters = 2000))
        ctrl = v.controller
        step!(ctrl, 5000)
        @test (ctrl.status[] === :paused) == defect
        @test occursin("need the same scale", ctrl.last_error[]) == defect
        @test says(SI.active_item(v.state).adapter) == defect
        if defect
            SI.fork!(ctrl)
            @test says(SI.active_item(v.state).adapter)          # starts from what the event led to
            SI.steer!(ctrl, :A)
            told = length(SI.active_item(v.state).adapter.repeated)
            step!(ctrl, 1)                                       # goes on when asked to, and says it once for each time
            @test ctrl.last_error[] == "" || length(SI.active_item(v.state).adapter.repeated) > told
            SI.restart!(ctrl)
            @test !says(SI.active_item(v.state).adapter)
        end
        close(v)
    end
    # right runs with much going on at one time
    drop = ODEProblem(ball!, [1.0, 0.0], (0.0, 5.0); callback = ContinuousCallback((u, t, i) -> u[1], bounce!))
    doses = ODEProblem(line!, [0.0], (0.0, 1.0); callback = CallbackSet((DiscreteCallback((u, t, i) -> t == 0.5, i -> (i.u[1] += k)) for k in 1:5)..., ContinuousCallback((u, t, i) -> u[1] - 0.5, i -> nothing)), tstops = [0.5])
    two = ODEProblem(line!, [0.0], (0.0, 1.0); callback = CallbackSet((ContinuousCallback((u, t, i) -> u[1] - x, i -> nothing) for x in (0.5, 0.5 + 1.0e-9))...))
    for prob in (drop, doses, two)
        @test !says(SI.SolutionAdapter(solve(prob, Tsit5())))
        v = inspect(prob, Tsit5())
        step!(v.controller, 5000)
        @test v.controller.status[] === :finished && !says(SI.active_item(v.state).adapter)
        close(v)
    end
    # neither the type of the time nor its direction matters
    @test SI._same_moment(1.0f0, 1.0f0 + 1.0f-5) && !SI._same_moment(1.0, 1.0 + 1.0e-5) && SI._same_moment(-0.5, -0.5 - 1.0e-15)
end

@testset "the components of a vector event are kept" begin
    prob = ODEProblem(
        (du, u, p, t) -> (du .= -1; nothing), [1.0, 1.0, 1.7], (0.0, 5.0);
        callback = VectorContinuousCallback((out, u, t, i) -> (out .= u; nothing), (i, k) -> (foreach(j -> iszero(k[j]) || (i.u[j] = 1.0), eachindex(k))), 3)
    )
    v = inspect(prob, Tsit5())
    ctrl = v.controller
    while SI._event_mark(le_integ(ctrl)) === nothing
        step!(ctrl, 1)
    end
    mark = SI._event_mark(le_integ(ctrl))
    @test count(!iszero, mark.mask) == 2
    SI.checkpoint!(ctrl)
    SI.fork!(ctrl)
    @test SI._event_mark(le_integ(ctrl)).mask == mark.mask
    fork = copy(le_until!(ctrl, 4.9).u)
    SI.steer!(ctrl, :A)
    @test le_until!(ctrl, 4.9)(4.9) ≈ SI.active_integ(ctrl)(4.9)
    whole = solve(prob, Tsit5())
    @test all(x -> -1.0e-9 <= x <= 1 + 1.0e-9, fork[1:2])
    @test minimum(minimum(u[1:3]) for u in whole.u) > -1.0e-6
    close(v)
end

le_dose(; fired = Ref(0)) = ODEProblem(
    (du, u, p, t) -> (du[1] = p[1]; nothing), [0.0], (0.0, 10.0), [1.0];
    callback = DiscreteCallback((u, t, i) -> t >= 2 && fired[] == 0, i -> (fired[] = 1; i.u[1] += 100)), tstops = collect(1.0:9)
)

@testset "callbacks with data of their own" begin
    prob = le_dose()
    v = inspect(prob, Tsit5())
    ctrl = v.controller
    SI.checkpoint!(ctrl)
    @test le_until!(ctrl, 5.0).u[1] ≈ 105
    SI.rewind!(ctrl)                                        # before the dose: it is given again
    @test le_until!(ctrl, 10.0).u[1] ≈ 110
    @test le_claim(v).level === SI.Exact
    SI.restart!(ctrl)
    step!(ctrl, 1)
    SI.fork!(ctrl; edits = [LE_P1 => 2.0])                    # neither run uses up the dose of the other
    t0 = le_item(v).provenance.start.t
    @test le_until!(ctrl, 10.0).u[1] ≈ 100 + t0 + 2(10 - t0)
    SI.steer!(ctrl, :A)
    @test le_until!(ctrl, 10.0).u[1] ≈ 110
    @test prob.kwargs[:callback].condition.fired[] == 0      # nor that of the caller's problem
    close(v)

    v = inspect(le_dose(), Tsit5())
    ctrl = v.controller
    le_until!(ctrl, 5.0)
    SI.fork!(ctrl)                                          # after the dose: it is not given again
    @test le_until!(ctrl, 10.0).u[1] ≈ 110
    # what the callback counted before the fork is not a number a script can start from: it solves the whole run
    @test le_claim(v).level === SI.Exact
    @test le_script(v, le_dose())(10.0)[1] ≈ 110
    close(v)

    # the model reads the same data as the callback
    on = Ref(true)
    switch = ODEProblem(
        (du, u, p, t) -> (du[1] = on[] ? 1.0 : 0.0; nothing), [0.0], (0.0, 4.0);
        callback = DiscreteCallback((u, t, i) -> t == 2, i -> (on[] = false)), tstops = [2.0]
    )
    v = inspect(switch, Tsit5())
    ctrl = v.controller
    SI.checkpoint!(ctrl)
    @test le_until!(ctrl, 4.0).u[1] ≈ 2
    SI.rewind!(ctrl)
    @test le_until!(ctrl, 4.0).u[1] ≈ 2
    SI.fork!(ctrl; point = SI.steered_item(ctrl).checkpoint)
    @test le_until!(ctrl, 4.0).u[1] ≈ 2
    close(v)
end

@testset "a callback that sets itself up says so" begin
    # like a periodic callback: `initialize` counts from the start of the run
    function pulses()
        next = Ref(0.0)
        cb = DiscreteCallback(
            (u, t, i) -> t == next[], i -> (i.u[1] += 1; next[] += 1; add_tstop!(i, next[]));
            initialize = (c, u, t, i) -> (next[] = t + 1; add_tstop!(i, next[]))
        )
        return ODEProblem((du, u, p, t) -> (du[1] = 0; nothing), [0.0], (0.0, 5.5); callback = cb, tstops = [2.5])
    end
    v = inspect(pulses(), Tsit5())
    ctrl = v.controller
    le_until!(ctrl, 3.0)
    SI.restart!(ctrl)
    @test le_claim(v).level === SI.Exact
    le_until!(ctrl, 2.5)
    SI.fork!(ctrl)                                          # the pulses at 3, 4 and 5 become 3.5, 4.5 and 5.5
    @test any(contains("set itself up again"), le_claim(v).caveats)
    close(v)
end

mutable struct LeStore
    x::Float64
    items::Vector{Any}
    const name::String
end
@testset "copies of callback data" begin
    s = LeStore(1.0, Any[Ref(1), [1, 2]], "s")
    inner = s.items[1]
    f = let s = s, d = Dict(:a => [1.0])
        () -> (s, d)
    end
    data = SI._mutable_data!(Any[], f)
    @test length(data) == 2
    kept = SI._kept_copy.(data)
    @test all(SI._same_data.(data, kept))
    s.x, inner[] = 2.0, 5
    push!(s.items, 3)
    f()[2][:b] = [2.0]
    @test !any(SI._same_data.(data, kept))
    SI._put_back!.(data, kept)
    @test all(SI._same_data.(data, kept))
    @test s.items[1] === inner && inner[] == 1 && length(s.items) == 2
    @test f()[2] == Dict(:a => [1.0])
    push!(f()[2][:a], 1.0)
    @test kept[2] == Dict(:a => [1.0]) || kept[1] == Dict(:a => [1.0])       # the copy stays a copy
    @test isempty(SI._mutable_data!(Any[], let c = Channel(1), t = "text", m = Main
        () -> (c, t, m)
    end))
end

le_births(agg = Direct()) = JumpProblem(
    DiscreteProblem([0, 1], (0.0, 200.0), [1.0, 0.0]), agg, MassActionJump([[2 => 1]], [[1 => 1]]; param_idxs = [1]); save_positions = (true, false)
)
function le_rate!(ctrl, t)
    n, t0 = le_integ(ctrl).u[1], le_integ(ctrl).t
    le_until!(ctrl, t)
    return (le_integ(ctrl).u[1] - n) / (le_integ(ctrl).t - t0)
end

@testset "edits reach the rates of a jump problem" begin
    constant(agg = Direct()) = JumpProblem(
        DiscreteProblem([0, 1], (0.0, 200.0), [1.0, 0.0]), agg, ConstantRateJump((u, p, t) -> p[1], i -> (i.u[1] += 1)),
        ConstantRateJump((u, p, t) -> p[2], i -> (i.u[2] += 1)); (agg isa Direct ? (;) : (; dep_graph = [[1], [2]]))...
    )
    for make in (le_births, constant), agg in (Direct(), SortingDirect())
        v = inspect(make(agg), SSAStepper())
        ctrl = v.controller
        le_until!(ctrl, 50.0)
        SI.set_parameter!(ctrl, LE_P1, 10.0)
        t0 = le_integ(ctrl).t
        @test 8 < le_rate!(ctrl, 199.0) < 12                # 1490 expected jumps: 10 ± 0.26
        sol = le_script(v, make(agg))
        @test 8 < (sol.u[end][1] - sol(t0)[1]) / (200 - t0) < 12
        close(v)
    end
    over_ode = JumpProblem(
        ODEProblem((du, u, p, t) -> (du .= 0; nothing), [0.0, 1.0], (0.0, 200.0), [1.0, 0.0]), Direct(),
        MassActionJump([[2 => 1]], [[1 => 1]]; param_idxs = [1])
    )
    v = inspect(over_ode, Tsit5())
    le_until!(v.controller, 50.0)
    SI.set_parameter!(v.controller, LE_P1, 10.0)
    @test 8 < le_rate!(v.controller, 199.0) < 12
    close(v)

    # its state holds a threshold, too
    variable() = JumpProblem(ODEProblem((du, u, p, t) -> (du .= 0; nothing), [0.0], (0.0, 100.0), [1.0]), Direct(), VariableRateJump((u, p, t) -> p[1], i -> (i.u[1] += 1)))
    v = inspect(variable(), Tsit5())
    le_until!(v.controller, 20.0)
    SI.set_parameter!(v.controller, LE_P1, 10.0)
    @test 8 < le_rate!(v.controller, 99.0) < 12
    @test 600 < le_script(v, variable()).u[end][1] < 1000     # 820 expected
    close(v)

    # the state is part of the rates
    v = inspect(JumpProblem(DiscreteProblem([1], (0.0, 1.0e6), [1.0e-3]), SortingDirect(), ConstantRateJump((u, p, t) -> p[1] * u[1], i -> (i.u[1] -= 1)); dep_graph = [[1]]), SSAStepper())
    SI.edit_state!(v.state.adapter, [10_000])
    t0 = le_integ(v.controller).t
    step!(v.controller, 100)
    @test le_integ(v.controller).t - t0 < 100              # about 10; without a reset, the first wait alone is 1000
    close(v)
end

@testset "a jump run can be rewound and restarted" begin
    v = inspect(le_births(), SSAStepper(); init_kwargs = (; seed = 7))
    ctrl = v.controller
    @test le_item(v).provenance.start.seed == 7
    @test occursin("seed = 0x0000000000000007", export_item(v.state; plot = false))
    le_until!(ctrl, 20.0)
    point = SI.checkpoint!(ctrl)
    le_until!(ctrl, 40.0)
    SI.set_parameter!(ctrl, LE_P1, 5.0)
    le_until!(ctrl, 60.0)
    SI.rewind!(ctrl)
    @test le_integ(ctrl).t == point.t && le_integ(ctrl).u == point.u && le_integ(ctrl).p[1] == 1.0
    @test 0.5 < le_rate!(ctrl, 199.0) < 1.5
    SI.set_parameter!(ctrl, LE_P1, 5.0)
    SI.restart!(ctrl)
    @test le_integ(ctrl).t == 0 && le_integ(ctrl).u == [0, 1] && le_integ(ctrl).p[1] == 5.0
    @test 4 < le_rate!(ctrl, 199.0) < 6
    @test le_claim(v).level === SI.SameDistribution
    close(v)
end

@testset "a run ended by its model is finished" begin
    prob = ODEProblem(
        (du, u, p, t) -> (du[1] = -p[1] * u[1]; nothing), [1.0], (0.0, 10.0), [1.0];
        callback = ContinuousCallback((u, t, i) -> u[1] - 0.5, terminate!)
    )
    v = inspect(prob, Tsit5())
    ctrl = v.controller
    step!(ctrl, 30)
    @test ctrl.status[] === :finished
    @test le_integ(ctrl).t ≈ log(2) rtol = 1.0e-3
    @test !SI.can_fork(ctrl).ok
    SI.restart!(ctrl)
    @test ctrl.status[] === :paused
    step!(ctrl, 1)
    @test le_integ(ctrl).t > 0
    close(v)
end

@testset "options of an integrator made by the caller" begin
    dose = DiscreteCallback((u, t, i) -> t == 1.0, i -> (i.u[1] += 1))
    prob = TestModels.lv_prob()
    v = inspect(init(prob, Tsit5(); reltol = 1.0e-8, abstol = 1.0e-9, dtmax = 0.05, callback = dose, tstops = [1.0]))
    ctrl = v.controller
    kw = v.state.adapter.init_kwargs
    @test kw.reltol == 1.0e-8 && kw.abstol == 1.0e-9 && kw.dtmax == 0.05 && kw.tstops == [1.0]
    @test isempty(v.state.adapter.unknown_options)
    # the script takes the callback from the options that the reader still has
    @test le_claim(v).level === SI.Exact && any(contains("`options`"), le_claim(v).caveats)
    le_until!(ctrl, 1.5)
    integ = le_integ(ctrl)
    @test le_script(v, prob; options = (; callback = dose))(integ.t) ≈ integ.u rtol = 1.0e-12
    SI.restart!(ctrl)
    step!(ctrl, 2)
    SI.fork!(ctrl)
    @test le_integ(ctrl).opts.reltol == 1.0e-8 && le_integ(ctrl).opts.dtmax == 0.05
    ref = solve(prob, Tsit5(); reltol = 1.0e-10, abstol = 1.0e-10, callback = dose, tstops = [1.0])
    integ = le_until!(ctrl, 3.0)
    @test integ.u ≈ ref(integ.t) rtol = 1.0e-6
    close(v)

    v = inspect(init(prob, Tsit5()))                       # nothing unusual: the script is the run
    step!(v.controller, 5)
    @test le_claim(v).level === SI.Exact
    close(v)
    v = inspect(init(le_births(), SSAStepper()))            # it only holds the problem without its jumps: they are put back
    ctrl = v.controller
    SI.set_parameter!(ctrl, LE_P1, 10.0)
    le_until!(ctrl, 50.0)
    @test SI.can_fork(ctrl).ok
    SI.fork!(ctrl; edits = [LE_P1 => 5.0])
    @test 3.5 < le_rate!(ctrl, 199.0) < 6.5
    SI.steer!(ctrl, :A)
    @test 8 < le_rate!(ctrl, 199.0) < 12
    close(v)
end

# Packages that come with others and are not dependencies of the tests themselves.
le_package(name) = (i = findfirst(m -> nameof(m) === name, collect(values(Base.loaded_modules))); i === nothing ? nothing : collect(values(Base.loaded_modules))[i])

@testset "callbacks that read the start of the run" begin
    # like a preset time callback: only times after the start are stops, and a dose at the start is given at once
    function doses()
        times = [2.0, 5.0]
        dose!(i) = (i.u[1] += 100)
        start(c, u, t, i) = begin
            foreach(s -> add_tstop!(i, s), filter(>(i.sol.prob.tspan[1]), times))
            t in times && dose!(i)
        end
        return ODEProblem((du, u, p, t) -> (du[1] = -0.5u[1]; nothing), [0.0], (0.0, 10.0); callback = DiscreteCallback((u, t, i) -> t in times, dose!; initialize = start))
    end
    v = inspect(doses(), Tsit5(); init_kwargs = (; reltol = 1.0e-9, abstol = 1.0e-9))
    ctrl = v.controller
    exact(t) = 100 * exp(-0.5(t - 2)) + (t >= 5 ? 100 * exp(-0.5(t - 5)) : 0.0)
    for tc in (2.0, 4.0)
        le_until!(ctrl, tc)
        tc == 4.0 || @test le_integ(ctrl).t == tc
        point = SI.checkpoint!(ctrl)
        le_until!(ctrl, 7.0)
        SI.rewind!(ctrl)
        @test le_integ(ctrl).u == point.u && issorted(v.state.adapter.ts)
        SI.fork!(ctrl)
        @test v.state.adapter.us[1] == point.u
        le_until!(ctrl, 7.0)
        @test le_integ(ctrl)(7.0)[1] ≈ exact(7.0) rtol = 1.0e-6
        # `initialize` would give the dose at the start of a script again: it solves the whole run
        @test le_claim(v).level === SI.Exact
        @test le_script(v, doses())(7.0)[1] ≈ exact(7.0) rtol = 1.0e-6
        SI.steer!(ctrl, :A)
        le_until!(ctrl, 7.0)
        @test le_integ(ctrl)(7.0)[1] ≈ exact(7.0) rtol = 1.0e-6
        SI.restart!(ctrl)
    end
    close(v)
end

@testset "stops that callbacks asked for" begin
    prob() = ODEProblem(
        (du, u, p, t) -> (du[1] = 1.0; nothing), [0.0], (0.0, 10.0), [1.0, 0.0];
        callback = CallbackSet(
            ContinuousCallback((u, t, i) -> u[1] - 1, i -> (i.p[2] = i.t + 3; add_tstop!(i, i.p[2]))),
            DiscreteCallback((u, t, i) -> t == i.p[2], i -> (i.u[1] += 100))
        )
    )
    v = inspect(prob(), Tsit5())
    ctrl = v.controller
    while le_integ(ctrl).p[2] == 0
        step!(ctrl, 1)
    end
    SI.checkpoint!(ctrl)
    SI.fork!(ctrl)
    @test le_until!(ctrl, 10.0).u[1] ≈ 110
    @test le_script(v, prob()).u[end][1] ≈ 110
    SI.steer!(ctrl, :A)
    le_until!(ctrl, 10.0)
    SI.rewind!(ctrl)
    @test le_until!(ctrl, 10.0).u[1] ≈ 110
    close(v)
end

@testset "a restart undoes what callbacks changed" begin
    prob() = ODEProblem((du, u, p, t) -> (du[1] = p[1]; nothing), [0.0], (0.0, 4.0), [1.0]; callback = ContinuousCallback((u, t, i) -> u[1] - 1, i -> (i.p[1] *= 0.5)))
    v = inspect(prob(), Tsit5())
    ctrl = v.controller
    le_until!(ctrl, 4.0)
    SI.restart!(ctrl)
    @test le_until!(ctrl, 4.0).u[1] ≈ 2.5
    @test le_script(v, prob()).u[end][1] ≈ 2.5
    SI.set_parameter!(ctrl, LE_P1, 2.0)                     # an edit stays
    SI.restart!(ctrl)
    @test le_integ(ctrl).p[1] == 2.0
    @test le_until!(ctrl, 4.0).u[1] ≈ 1 + 3.5
    @test le_script(v, prob()).u[end][1] ≈ 1 + 3.5
    close(v)
end

@testset "a failed rewind changes nothing" begin
    broken = Ref(false)
    prob = ODEProblem((du, u, p, t) -> (du[1] = 1.0; nothing), [0.0], (0.0, 4.0), [1.0]; callback = DiscreteCallback((u, t, i) -> false, i -> nothing; initialize = (c, u, t, i) -> Main.LE_BROKEN[] && error("no start")))
    @eval Main LE_BROKEN = $broken
    v = inspect(prob, Tsit5())
    ctrl = v.controller
    step!(ctrl, 2)
    SI.checkpoint!(ctrl)
    step!(ctrl, 2)
    before = (le_integ(ctrl), le_integ(ctrl).t, copy(v.state.adapter.ts))
    broken[] = true
    @test_throws Exception SI.rewind!(ctrl)
    @test before[1] === le_integ(ctrl) && before[2] == le_integ(ctrl).t && before[3] == v.state.adapter.ts
    broken[] = false
    step!(ctrl, 1)
    @test issorted(v.state.adapter.ts)
    close(v)
end

@testset "a state that grew starts at its old size" begin
    grow() = ODEProblem((du, u, p, t) -> (du .= u; nothing), [0.6], (0.0, 3.0); callback = ContinuousCallback((u, t, i) -> maximum(u) - 1, i -> (resize!(i, length(i.u) + 1); i.u .= 0.5)))
    v = inspect(grow(), Tsit5())
    ctrl = v.controller
    last_ = copy(le_until!(ctrl, 3.0).u)
    @test length(last_) > 2
    SI.restart!(ctrl)
    @test le_integ(ctrl).u == [0.6]
    @test le_until!(ctrl, 3.0).u ≈ last_
    close(v)
end

@testset "a restarted stochastic run has the distribution of a first one" begin
    prob = SDEProblem((du, u, p, t) -> (du[1] = 0.0; nothing), (du, u, p, t) -> (du[1] = 1.0; nothing), [0.0], (0.0, 1.0))
    ctrl = inspect(prob, SOSRI()).controller
    ends = Float64[]
    for _ in 1:400
        SI.restart!(ctrl)
        push!(ends, le_until!(ctrl, 1.0).u[1])
    end
    @test 0.75 < sum(abs2, ends) / length(ends) < 1.25     # variance 1, standard error 0.07
    close(ctrl)
end

@testset "data held twice" begin
    a, b = [1.0], [2.0]
    data = Any[Any[a, b]]
    kept = SI._kept_copies(data)
    data[1][2] = a                                         # both are one object now
    seen = Base.IdDict{Any, Any}()
    foreach((x, k) -> SI._put_back!(x, k, seen), data, kept)
    @test data[1][1] == [1.0] && data[1][2] == [2.0]
    twice = Any[a, a]
    kept = SI._kept_copies(Any[twice])
    twice[2] = [9.0]
    SI._put_back!(twice, kept[1])
    @test twice[1] === twice[2]

    p = [1.0]
    prob = ODEProblem((du, u, p, t) -> (du[1] = p[1]; nothing), [0.0], (0.0, 4.0), p; callback = DiscreteCallback((u, t, i) -> t == 2, i -> (p[1] = 0.0)), tstops = [2.0])
    v = inspect(prob, Tsit5())
    ctrl = v.controller
    @test le_claim(v).level === SI.Unverified
    SI.checkpoint!(ctrl)
    SI.fork!(ctrl)
    @test le_until!(ctrl, 4.0).u[1] ≈ 2
    SI.steer!(ctrl, :A)
    le_until!(ctrl, 4.0)
    SI.rewind!(ctrl)
    @test le_until!(ctrl, 4.0).u[1] ≈ 2
    close(v)
end

@testset "periodic callbacks and static states" begin
    cbs = try
        Base.require(Base.PkgId(Base.UUID("459566f4-90b8-5000-8ac3-15dfb0a30def"), "DiffEqCallbacks"))
    catch
        nothing
    end
    sa = le_package(:StaticArrays)
    if cbs === nothing
        @test_skip cbs
    else
        pulses() = ODEProblem((du, u, p, t) -> (du[1] = -0.5u[1]; nothing), [0.0], (0.0, 10.0); callback = @invokelatest cbs.PeriodicCallback(i -> (i.u[1] += 100), 1.0))
        exact(t) = sum(100 * exp(-0.5(t - s)) for s in 1:floor(Int, t); init = 0.0)
        v = inspect(pulses(), Tsit5(); init_kwargs = (; reltol = 1.0e-9, abstol = 1.0e-9))
        ctrl = v.controller
        le_until!(ctrl, 2.5)
        SI.restart!(ctrl)
        @test le_claim(v).level === SI.Exact
        # its schedule is kept per task, and Play steps in one of its own
        fetch(@async le_until!(ctrl, 2.5))
        t = le_integ(ctrl).t
        @test le_integ(ctrl).u[1] ≈ exact(t) rtol = 1.0e-6
        # a fork goes on with the schedule, and leaves that of the run it came from alone
        SI.fork!(ctrl)
        le_until!(ctrl, 6.5)
        @test le_integ(ctrl)(6.2)[1] ≈ exact(6.2) rtol = 1.0e-6
        @test le_claim(v).level === SI.Exact
        @test le_script(v, pulses())(6.2)[1] ≈ exact(6.2) rtol = 1.0e-6
        SI.steer!(ctrl, :A)
        le_until!(ctrl, 6.5)
        @test le_integ(ctrl)(6.2)[1] ≈ exact(6.2) rtol = 1.0e-6
        close(v)
    end
    if sa === nothing
        @test_skip sa
    else
        SVector = sa.SVector
        make() = ODEProblem((u, p, t) -> SVector(u[2], -p[1] * u[1]), SVector(1.0, 0.0), (0.0, 5.0), [1.0])
        v = inspect(make(), Tsit5())
        ctrl = v.controller
        step!(ctrl, 5)
        @test ctrl.status[] === :paused && length(v.state.adapter.ts) == 6
        SI.set_parameter!(ctrl, LE_P1, 2.0)
        SI.fork!(ctrl; edits = [Symbol("u[1]") => 0.5])
        integ = le_until!(ctrl, 3.0)
        sol = le_script(v, make())
        @test sol(integ.t) ≈ integ.u rtol = 1.0e-8
        close(v)
    end
end

@testset "a callback of a problem is applied once, also by an integrator made by the caller" begin
    v = inspect(init(le_dose(), Tsit5()))
    ctrl = v.controller
    @test le_until!(ctrl, 10.0).u[1] ≈ 110
    SI.restart!(ctrl)
    @test le_until!(ctrl, 10.0).u[1] ≈ 110
    close(v)
end

@testset "a jump run ends at the end of its span" begin
    v = inspect(le_births(), SSAStepper())
    ctrl = v.controller
    le_until!(ctrl, Inf)
    t1 = le_integ(ctrl).sol.prob.tspan[2]
    @test ctrl.status[] === :finished
    @test v.state.adapter.ts[end] == t1 && issorted(v.state.adapter.ts)
    close(v)
end
