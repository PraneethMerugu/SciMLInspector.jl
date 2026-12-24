# Runs every case of the support table. `SCIML_INSPECTOR_SUPPORT` selects groups or cases (separated by `|`).
using Test
include(joinpath(@__DIR__, "support", "harness.jl"))
include(joinpath(@__DIR__, "support", "cases.jl"))
using .SupportHarness: run_case

const PICKED = filter(!isempty, split(get(ENV, "SCIML_INSPECTOR_SUPPORT", ""), '|'))
const TABLE = get(ENV, "SCIML_INSPECTOR_SUPPORT_TABLE", "")

report(o) = begin
    line = join((o.case, o.op, o.status, o.claim, o.off, o.note), '\t')
    isempty(TABLE) ? o.status in (:ok, :na) || println(line) : open(io -> println(io, line), TABLE, "a")
end
@testset "support table" begin
    for c in SupportCases.cases
        isempty(PICKED) || string(c.group) in PICKED || c.name in PICKED || continue
        @testset "$(c.group): $(c.name)" begin
            for o in run_case(c; each = report)
                @test (o.op, o.status) == (o.op, o.status in (:wrong, :error) ? :ok : o.status)
            end
        end
    end
end
