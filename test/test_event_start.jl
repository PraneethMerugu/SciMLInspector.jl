# Two ways to start a run at an event without having it again: the fields of the integrator that the package sets, which are not
# public, and a condition that is first checked a little later, which needs public things only. Both have to give the same numbers,
# so that the second can take over when a solver renames the fields (DESIGN.md §9).
using Test, SciMLInspector
using SciMLBase, CommonSolve
using OrdinaryDiffEqTsit5: Tsit5
using OrdinaryDiffEqVerner: Vern7
using OrdinaryDiffEqRosenbrock: Rodas5P
using OrdinaryDiffEqBDF: FBDF
using StochasticDiffEq: SOSRI
using JumpProcesses: JumpProblem, VariableRateJump, Direct
using DelayDiffEq: MethodOfSteps
using Sundials: CVODE_BDF
using LinearAlgebra: Diagonal

const ES = SciMLInspector
const ES_TIMES = Float64[]

es_with_condition(c, condition) = Base.typename(typeof(c)).wrapper((f === :condition ? condition : getfield(c, f) for f in fieldnames(typeof(c)))...)
es_first_check(i, c, t0) = t0 + i.dt * c.repeat_nudge
es_early(i, c, t0, t) = i.tprev == t0 && (es_first_check(i, c, t0) - t) * sign(i.dt) >= 0

# `c` for a run that starts at `t0`, where the components `fired` of its condition had their event.
function es_later(c::ContinuousCallback, t0, fired)
    g = c.condition
    return es_with_condition(c, (u, t, i) -> es_early(i, c, t0, t) ? (e = es_first_check(i, c, t0); g(i(e), e, i)) : g(u, t, i))
end
function es_later(c::VectorContinuousCallback, t0, fired)
    g = c.condition
    return es_with_condition(
        c, (out, u, t, i) -> begin
            g(out, u, t, i)
            es_early(i, c, t0, t) || return nothing
            e, late = es_first_check(i, c, t0), similar(out)
            g(late, i(e), e, i)
            out[fired] .= late[fired]
            nothing
        end
    )
end

es_osc!(du, u, p, t) = (du[1] = u[2]; du[2] = -u[1]; nothing)
es_note!(i, k...) = (push!(ES_TIMES, i.t); nothing)
es_scalar() = ContinuousCallback((u, t, i) -> u[1] - 0.5, es_note!)
es_vector() = VectorContinuousCallback((o, u, t, i) -> (o[1] = u[1] - 0.5; o[2] = u[2] + 0.2; o[3] = u[1] + 0.7; nothing), es_note!, 3)
es_state(u) = hasproperty(u, :jump_u) ? copy(u.u) : copy(u)
function es_finish!(i)
    empty!(ES_TIMES)
    solve!(i)
    return copy(ES_TIMES), es_state(i.u)
end

# `make(u, t, past, callback)` makes the integrator of a run, from the beginning where `u` is `nothing`.
const ES_TOL = (; reltol = 1.0e-7, abstol = 1.0e-7)
es_start(prob, u, t) = u === nothing ? prob : remake(prob; u0 = u, tspan = (t, prob.tspan[2]))
es_plain(prob, alg; kw...) = (u, t, past, callback) -> init(es_start(prob, u, t), alg; callback, ES_TOL..., kw...)
es_ode(span = (0.0, 12.0)) = ODEProblem(es_osc!, [0.0, 1.0], span)
es_delay!(du, u, h, p, t) = (du[1] = -2h(p, t - 1.0)[1] + 0.3u[1]; nothing)
es_dde(u, t, past, callback) = init(
    u === nothing ? DDEProblem(es_delay!, [1.0], (p, s) -> [1.0], (0.0, 12.0); constant_lags = [1.0]) :
        DDEProblem(es_delay!, u, (p, s; idxs = nothing) -> s < 0 ? [1.0] : past(s), (t, 12.0); constant_lags = [1.0]),
    MethodOfSteps(Tsit5()); callback, ES_TOL...
)
es_jumps(u, t, past, callback) = init(
    JumpProblem(es_start(es_ode(), u, t), Direct(), VariableRateJump((u, p, t) -> 0.5 + 0.4u[1]^2, i -> (i.u[2] *= 0.98))), Tsit5(); callback, seed = 0x22, ES_TOL...
)
const ES_RUNS = [
    "Tsit5" => es_plain(es_ode(), Tsit5()), "fixed steps" => es_plain(es_ode(), Tsit5(); adaptive = false, dt = 0.05),
    "backwards" => es_plain(es_ode((12.0, 0.0)), Tsit5()), "Vern7" => es_plain(es_ode(), Vern7()),
    "Rodas5P" => es_plain(es_ode(), Rodas5P()), "FBDF" => es_plain(es_ode(), FBDF()), "CVODE_BDF" => es_plain(es_ode(), CVODE_BDF()),
    "DAE" => es_plain(
        ODEProblem(ODEFunction((du, u, p, t) -> (es_osc!(du, u, p, t); du[3] = u[1] + u[2] - u[3]; nothing); mass_matrix = Diagonal([1.0, 1.0, 0.0])), [0.0, 1.0, 1.0], (0.0, 12.0)), Rodas5P()
    ),
    "SDE" => es_plain(SDEProblem(es_osc!, (du, u, p, t) -> (du .= 0.05), [0.0, 1.0], (0.0, 12.0)), SOSRI(); seed = 0x11, reltol = 1.0e-3, abstol = 1.0e-3),
    "jumps" => es_jumps, "delay" => es_dde,
]

@testset "$name, $(nameof(callback))" for (name, make) in ES_RUNS, callback in (es_scalar, es_vector)
    name == "delay" && callback === es_vector && continue          # has one state
    needed = 0
    for n in 1:3
        i = make(nothing, nothing, nothing, callback())
        empty!(ES_TIMES)
        while length(ES_TIMES) < n && !ES.integrator_finished(i)
            step!(i)
        end
        @test length(ES_TIMES) >= n
        u, t, mark, past = es_state(i.u), i.t, ES._event_mark(i), deepcopy(i.sol)
        @test mark !== nothing
        nothing_done = es_finish!(make(u, t, past, callback()))
        told = make(u, t, past, callback())
        ES._set_event!(told, mark)
        told = es_finish!(told)
        @test isequal(told, es_finish!(make(u, t, past, es_later(callback(), t, findall(!iszero, mark.mask)))))
        needed += !isequal(told, nothing_done)
        name in ("SDE", "jumps") || @test length(told[1]) == length(es_finish!(i)[1])      # as many as the unbroken run
    end
    @test needed > 0                                              # without either, some start has its event again
end
