using Test
using SciMLInspector
using Aqua: Aqua
using ExplicitImports: ExplicitImports

@testset "Aqua" begin
    Aqua.test_all(SciMLInspector; persistent_tasks = false)
end

@testset "ExplicitImports" begin
    @test ExplicitImports.check_no_implicit_imports(SciMLInspector) === nothing
    @test ExplicitImports.check_no_stale_explicit_imports(SciMLInspector) === nothing
    @test ExplicitImports.check_all_explicit_imports_via_owners(SciMLInspector) === nothing
    # the precompile workload talks to a page with the HTTP and MsgPack that Bonito uses, which are not dependencies of ours
    # Makie's own recipes reach its compute graph through Makie as well
    @test ExplicitImports.check_all_qualified_accesses_via_owners(SciMLInspector; ignore = (:HTTP, :MsgPack, :ComputePipeline, :add_input!)) === nothing
    @test ExplicitImports.check_no_self_qualified_accesses(SciMLInspector) === nothing
end
