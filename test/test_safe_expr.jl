using Test
using SciMLInspector
using SciMLInspector: SymbolDescriptor, SafeExprError, parse_safe_expr, eval_compiled, expr_truthy

const CAT = SymbolDescriptor[
    SymbolDescriptor(:t, :t, :independent),
    SymbolDescriptor(:x, 1, :state),
    SymbolDescriptor(:y, 2, :state),
    SymbolDescriptor(Symbol("u[1]"), 1, :state),
    SymbolDescriptor(:a, nothing, :parameter),
    SymbolDescriptor(:u, :u, :field),
]

vals(; x = 2.0, y = -1.0, t = 0.5, a = 3.0, u = [1.0, -2.0, 0.0]) = d -> d.name === :x ? x : d.name === :y ? y :
    d.name === :t ? t : d.name === :a ? a : d.name === Symbol("u[1]") ? 7.0 : d.name === :u ? u : error("unexpected $(d.name)")

ev(s; kw...) = eval_compiled(parse_safe_expr(s, CAT), vals(; kw...))
err(s) = try
    parse_safe_expr(s, CAT)
    nothing
catch e
    e isa SafeExprError || rethrow()
    e.msg
end

@testset "arithmetic and functions" begin
    @test ev("x + y * a") == 2.0 + (-1.0) * 3.0
    @test ev("x^2 - sqrt(abs(y))") ≈ 3.0
    @test ev("exp(0) + log(1) + sin(0) + cos(0) + tanh(0)") ≈ 2.0
    @test ev("min(x, y) + max(x, y)") == 1.0
    @test ev("pi") ≈ π
    @test ev("u[1] + t") == 7.5
    @test ev("x .+ y") == 1.0
    @test ev("-x") == -2.0
end

@testset "logic, comparisons, ifelse" begin
    @test ev("x > 1") === true
    @test ev("0 < x <= 2") === true
    @test ev("0 < x < 2") === false
    @test ev("x > 1 && y > 0") === false
    @test ev("x > 1 || y > 0") === true
    @test ev("!(x > 1)") === false
    @test ev("ifelse(x > 1, a, -a)") == 3.0
    @test ev("x > 1 ? a : -a") == 3.0
    @test ev("x ≥ 2 && y ≤ -1 && x ≠ y") === true
    # scalar short-circuit: the right side would throw a DomainError if evaluated
    @test ev("y > 0 && sqrt(y) > 1") === false
    @test ev("y < 0 || sqrt(y) > 1") === true
end

@testset "broadcast over fields" begin
    @test ev("u > 0") == [true, false, false]
    @test ev("abs(u) + a") == [4.0, 5.0, 3.0]
    @test ev("ifelse(u > 0, u, 0)") == [1.0, 0.0, 0.0]
    @test ev("u > -3 && u < 1") == [false, true, true]
end

@testset "rejections are structured errors" begin
    @test occursin("Unknown name `z`", err("z + 1"))
    @test occursin("Available: ", err("z + 1"))
    @test occursin("not allowed", err("run(`ls`)"))
    @test occursin("not allowed", err("eval(:(1+1))"))
    @test occursin("Assignments", err("x = 1"))
    @test occursin("Field access", err("x.y"))
    @test occursin("String", err("\"abc\""))
    @test occursin("Macros", err("@time x"))
    @test err("x; y") !== nothing
    @test occursin("Parse error", err("x +"))
    @test occursin("integer literals", err("u[x]"))
    @test occursin("empty", err("   "))
    @test occursin("longer", err("x+" ^ 300 * "x"))
    @test occursin("Quoted", err(":x"))
    @test_throws SafeExprError ev("sqrt(y)")   # DomainError is wrapped
    @test occursin("Evaluation error", try
        ev("sqrt(y)")
    catch e
        e.msg
    end)
end

@testset "watch truthiness" begin
    @test expr_truthy(true)
    @test !expr_truthy(0.0)
    @test !expr_truthy(NaN)
    @test expr_truthy(2.0)
    @test expr_truthy([false, true])
    @test !expr_truthy([false, false])
end

@testset "used symbols are tracked" begin
    c = parse_safe_expr("x * a + x", CAT)
    @test [d.name for d in c.used] == [:x, :a]
    @test c.source == "x * a + x"
end
