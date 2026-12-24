# Precompile workload: what a user does first, with a made-up model and solver, so that no solver package is
# needed. The first plot then appears about 3 s after loading instead of 30 s. To turn it off while working on this
# package, see "Loading time" in the README.

include("page/page_client.jl")

# An explicit Euler solver with the parts of an integrator that a live view uses.
struct _WorkloadAlg <: SciMLBase.AbstractODEAlgorithm end
mutable struct _WorkloadIntegrator{F, S} <: SciMLBase.AbstractODEIntegrator{_WorkloadAlg, true, Vector{Float64}, Float64}
    const f::F
    const sol::S
    const alg::_WorkloadAlg
    p::Vector{Float64}
    u::Vector{Float64}
    uprev::Vector{Float64}
    t::Float64
    tprev::Float64
end
const _WORKLOAD_DT = 0.1

(integ::_WorkloadIntegrator)(t::Real) = integ.uprev .+ (t - integ.tprev) / (integ.t - integ.tprev) .* (integ.u .- integ.uprev)
SII.symbolic_container(integ::_WorkloadIntegrator) = integ.f
SII.parameter_values(integ::_WorkloadIntegrator) = integ.p
SII.state_values(integ::_WorkloadIntegrator) = integ.u
SII.current_time(integ::_WorkloadIntegrator) = integ.t
SciMLBase.derivative_discontinuity!(::_WorkloadIntegrator, ::Bool) = nothing
function SciMLBase.reinit!(integ::_WorkloadIntegrator, u; t0, _...)
    copyto!(integ.u, u)
    copyto!(integ.uprev, u)
    integ.t = integ.tprev = t0
    return nothing
end
function CommonSolve.init(prob::SciMLBase.ODEProblem, alg::_WorkloadAlg; _...)
    sol = SciMLBase.build_solution(prob, alg, [prob.tspan[1]], [copy(prob.u0)])
    return _WorkloadIntegrator(prob.f, sol, alg, prob.p, copy(prob.u0), copy(prob.u0), prob.tspan[1], prob.tspan[1])
end
function CommonSolve.solve(prob::SciMLBase.ODEProblem, alg::_WorkloadAlg; _...)
    integ, us = CommonSolve.init(prob, alg), [copy(prob.u0)]
    ts = prob.tspan[1]:_WORKLOAD_DT:prob.tspan[2]
    for _ in 2:length(ts)
        CommonSolve.step!(integ)
        push!(us, copy(integ.u))
    end
    return SciMLBase.build_solution(prob, alg, collect(ts), us; retcode = SciMLBase.ReturnCode.Success)
end
function CommonSolve.step!(integ::_WorkloadIntegrator)
    copyto!(integ.uprev, integ.u)
    du = similar(integ.u)
    integ.f(du, integ.u, integ.p, integ.t)
    integ.tprev = integ.t
    integ.t += _WORKLOAD_DT
    integ.u .+= _WORKLOAD_DT .* du
    return nothing
end

_workload_rhs!(du, u, p, t) = (du[1] = p[1] * u[2]; du[2] = -p[2] * u[1]; nothing)
_workload_problem(a) = SciMLBase.ODEProblem(
    SciMLBase.ODEFunction(_workload_rhs!; sys = SII.SymbolCache([:x, :y], [:a, :b], :t)), [1.0, 0.0], (0.0, 5.0), [a, 1.0]
)
function _workload_solution(a)
    ts = collect(0.0:0.25:5.0)
    return SciMLBase.build_solution(_workload_problem(a), _WorkloadAlg(), ts, [[cos(t), -sin(t)] for t in ts]; retcode = SciMLBase.ReturnCode.Success)
end
_workload_decay!(du, u, p, t) = (du .= .-p[1] .* u; nothing)
function _workload_field()
    prob = SciMLBase.ODEProblem(_workload_decay!, sin.(1:40), (0.0, 1.0), [1.0])
    ts = collect(0.0:0.1:1.0)
    return SciMLBase.build_solution(prob, _WorkloadAlg(), ts, [exp(-t) .* prob.u0 for t in ts]; retcode = SciMLBase.ReturnCode.Success)
end

# Show `v` with `_with_page` or `_without_page`, use it, and leave nothing running.
function _workload_view(use, shown, v::InspectorView)
    try
        shown(v) do drawn
            drawn()
            use(v, drawn)
        end
    finally
        close(v)
        v.controller === nothing || wait(v.controller.task)
    end
    return nothing
end

function _workload_views(shown)
    sols = [_workload_solution(1.0 + k / 10) for k in 1:4]
    v = inspect(sols[1]; solve_kwargs = (;))
    add_plot!(v.state, TimeseriesSpec())       # before the page: WGLMakie asks a real browser about new plots
    remove_plot!(v.state, 3)
    _workload_view(shown, v) do v, drawn
        go_to_frame!(v.state, 3)
        drawn()
        # the first move of a slider
        d = first(filter(d -> d.kind === :parameter, resolve_symbols(v.state.adapter)))
        tr = set_trial_value!(v.state, :A, d, 1.5)
        _wait_until(() -> !is_busy(tr.resolver), "the solve")
        tr.resolver.status[] === :done || error("the workload run was not solved again: $(tr.resolver.message[])")
        drawn()
        keep_trial!(v.state, :A)
        drawn()
    end
    _workload_view(shown, inspect(_workload_problem(1.0), _WorkloadAlg())) do v, drawn
        ctrl = v.controller
        CommonSolve.step!(ctrl)
        drawn()
        CommonSolve.step!(ctrl)
        drawn()
        play!(ctrl)
        n = frame_count(v.state.adapter)
        _wait_until(() -> (ctrl.ack_tick[] = ctrl.render_tick[]; frame_count(v.state.adapter) > n + 1), "the run")
        pause!(ctrl)
        checkpoint!(ctrl)
        set_parameter!(ctrl, :a, 1.2)
        CommonSolve.step!(ctrl)
        rewind!(ctrl)
        drawn()
        fork!(ctrl; edits = (:b => 0.8,))
        CommonSolve.step!(ctrl)
        drawn()
    end
    _workload_view((_...) -> nothing, shown, inspect(sols[1], sols[2]))
    _workload_view((_...) -> nothing, shown, inspect(sols))
    _workload_view((_...) -> nothing, shown, inspect(_workload_field()))
    return nothing
end

# Try each way of showing a view until one works; returns it, or `nothing`. Never an error: a build machine may
# forbid even local ports, and a new Bonito may lack an internal name. Then less is compiled ahead.
function _run_workload(ways = (_with_page, _without_page))
    for shown in ways
        try
            _workload_views(shown)
            return shown
        catch e
            e isa InterruptException && rethrow()
            @warn "SciMLInspector: precompiling the views $(shown === last(ways) ? "failed; the first view will take longer" : "with a page failed; trying without")" exception = e
        end
    end
    return nothing
end

PrecompileTools.@setup_workload begin
    catalog = [SymbolDescriptor(:t, :t, :independent), SymbolDescriptor(:x, 1, :state), SymbolDescriptor(:y, 2, :state)]
    PrecompileTools.@compile_workload begin
        c = parse_safe_expr("x > 0.5 && y < 2 ? sqrt(abs(x)) : -y", catalog)
        eval_compiled(c, d -> d.name === :x ? 1.0 : 0.5)
        inspector_css()
        contrast_ratio("#ffffff", "#000000")
        _run_workload()
        # as WGLMakie does after its workload: stops the tasks, servers and timers of both packages
        Bonito.cleanup_globals()
        Makie.cleanup_globals()
    end
end
