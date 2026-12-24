# The precompile workload (src/precompile.jl): both ways of showing a view work, a machine without ports or a changed
# Bonito only costs coverage, and nothing that was running at build time is stored in the package image.

using Test
using SciMLInspector
using Bonito: Bonito
using Makie: Makie
using OrdinaryDiffEqTsit5: Tsit5
using .TestModels
const SI = SciMLInspector

@testset "compiled ahead for every problem" begin
    # code that builds a view must not depend on the type of the problem or solver: it would be compiled again for each
    views = [inspect(TestModels.lv_sol()), inspect(TestModels.heat1_sol()), inspect(TestModels.lv_prob(), Tsit5())]
    @test allequal(typeof(v.build) for v in views)
    foreach(close, views)
end

@testset "workload" begin
    tasks = length(Makie.TRACKED_TASKS)
    @test SI._run_workload() === SI._with_page
    # what a build machine without local ports, or a Bonito without an internal name, does
    no_page(f, v) = Bonito.a_name_that_is_gone()
    way = @test_logs (:warn, r"trying without") SI._run_workload((no_page, SI._without_page))
    @test way === SI._without_page
    @test (@test_logs (:warn,) (:warn, r"will take longer") SI._run_workload((no_page, no_page))) === nothing
    @test timedwait(() -> length(Makie.TRACKED_TASKS) <= tasks, 10) === :ok      # WGLMakie's loops end with the page
end

# Runs in a fresh process: everything reachable from the package's globals and from constants in its compiled code.
const IMAGE_CHECK = raw"""
using SciMLInspector
const SI = SciMLInspector
using SciMLInspector: Bonito, Makie, WGLMakie, Observables
const RUNNING = Union{Task, Timer, Bonito.Session, Bonito.Server, Makie.Figure, Makie.Scene, WGLMakie.Screen, SI.SessionState, SI.LiveController, Observables.ObserverFunction}
function running(roots)
    seen, todo, found = IdDict{Any, Nothing}(), collect(Any, roots), Set{String}()
    while !isempty(todo)
        x = pop!(todo)
        (isbits(x) || x isa Union{Module, Type, Symbol, String, Method, Core.MethodInstance, Core.CodeInstance, Core.TypeName, Expr} || haskey(seen, x)) && continue
        seen[x] = nothing
        x isa RUNNING && push!(found, string(nameof(typeof(x))))
        if x isa Union{Array, Memory, Core.SimpleVector}
            foreach(i -> isassigned(x, i) && push!(todo, x[i]), eachindex(x))
        else
            foreach(i -> isdefined(x, i) && push!(todo, getfield(x, i)), 1:nfields(x))
        end
    end
    return found
end
globals = Any[getglobal(SI, n) for n in names(SI; all = true) if isdefined(SI, n)]
constants = Any[]
for f in globals, m in methods(f)
    m.module === SI && isdefined(m, :roots) && push!(constants, m.roots)
end
length(constants) > 100 || error("the check looked at $(length(constants)) methods only")
isempty(running(Any[Ref{Any}(Timer(0))])) && error("the check finds nothing")
found = running([globals; constants])
isempty(found) || error("in the package image: $(join(found, ", "))")
Bonito.GLOBAL_SERVER[] === nothing && isempty(Bonito.SERVER_CLEANUP_TASKS) || error("a Bonito server")
isempty(SI._CELL_WORKSPACES) && isempty(SI._CELL_PAGES) || error("notebook cells")
print("clean")
"""

@testset "nothing running in the package image" begin
    @test readchomp(`$(Base.julia_cmd()) --startup-file=no --project=$(Base.active_project()) -e $IMAGE_CHECK`) == "clean"
end
