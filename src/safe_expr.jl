# SafeExpr: a whitelisted expression language over SII names, interpreted without `eval`.
#
# Grammar (Julia surface syntax, parsed by `Meta.parse`, then validated node by node):
#   numbers, `true`/`false`, `pi`/`π`/`Inf`/`NaN`, resolved identifiers (`x`, `a`, `t`),
#   integer-literal indexing of resolved names (`u[1]`, `k[2]`),
#   calls to the whitelisted functions below (dotted forms such as `.+` are accepted),
#   comparisons (also chained), `&&`, `||`, `!`, and `c ? a : b` (lowered to `ifelse`).
# Everything else (assignment, field access, strings, macros, interpolation, blocks, ...)
# is rejected with a `SafeExprError`. Evaluation broadcasts, so a `:field` symbol bound to an
# array yields an elementwise result.

"""
    SafeExprError(msg)

Structured, user-facing error for expression parsing, validation, name resolution, or
evaluation. `sprint(showerror, e)` returns just `msg`, suitable for direct display.
"""
struct SafeExprError <: Exception
    msg::String
end
Base.showerror(io::IO, e::SafeExprError) = print(io, e.msg)

const SAFE_FUNCTIONS = Dict{Symbol, Any}(
    :+ => +, :- => -, :* => *, :/ => /, :^ => ^,
    :sqrt => sqrt, :exp => exp, :log => log, :log10 => log10, :abs => abs, :sign => sign,
    :sin => sin, :cos => cos, :tan => tan, :tanh => tanh, :sinh => sinh, :cosh => cosh,
    :atan => atan, :hypot => hypot, :min => min, :max => max, :clamp => clamp,
    :floor => floor, :ceil => ceil, :ifelse => ifelse, :real => real, :imag => imag, :angle => angle,
    :< => <, :> => >, :<= => <=, :>= => >=, :(==) => ==, :!= => !=,
    :≤ => <=, :≥ => >=, :≠ => !=, :! => !,
)

const SAFE_CONSTANTS = Dict{Symbol, Float64}(:pi => Float64(pi), :π => Float64(pi), :Inf => Inf, :NaN => NaN)

const _MAX_EXPR_CHARS = 500
const _MAX_EXPR_NODES = 400
const _MAX_EXPR_DEPTH = 48

abstract type SENode end

struct SEConst <: SENode
    v::Union{Bool, Float64}
end

struct SESym <: SENode
    desc::SymbolDescriptor
end

struct SECall <: SENode
    name::Symbol
    f::Any
    args::Vector{SENode}
end

struct SEAnd <: SENode
    a::SENode
    b::SENode
end

struct SEOr <: SENode
    a::SENode
    b::SENode
end

"""
    CompiledExpr

Result of [`compile_symbolic_expr`](@ref): the source text, the validated AST, and the
descriptors it reads. Evaluate with `evaluate_expr`.
"""
struct CompiledExpr
    source::String
    root::SENode
    used::Vector{SymbolDescriptor}
end

Base.show(io::IO, c::CompiledExpr) = print(io, "CompiledExpr(", repr(c.source), ")")

mutable struct _ParseCtx
    catalog::Dict{Symbol, SymbolDescriptor}
    used::Vector{SymbolDescriptor}
    nodes::Int
end

function _available_names(ctx::_ParseCtx)
    names = sort!(collect(String.(keys(ctx.catalog))))
    shown = names[1:min(end, 12)]
    tail = length(names) > 12 ? ", …" : ""
    return isempty(shown) ? "(none)" : join(shown, ", ") * tail
end

function _resolve(ctx::_ParseCtx, name::Symbol)
    d = get(ctx.catalog, name, nothing)
    if d === nothing
        haskey(SAFE_CONSTANTS, name) && return SEConst(SAFE_CONSTANTS[name])
        name in (:true, :false) && return SEConst(name === :true)
        throw(SafeExprError("Unknown name `$name`. Available: $(_available_names(ctx))"))
    end
    d in ctx.used || push!(ctx.used, d)
    return SESym(d)
end

function _lower(ctx::_ParseCtx, ex, depth::Int)
    ctx.nodes += 1
    ctx.nodes > _MAX_EXPR_NODES && throw(SafeExprError("Expression is too large"))
    depth > _MAX_EXPR_DEPTH && throw(SafeExprError("Expression is nested too deeply"))
    if ex isa Bool
        return SEConst(ex)
    elseif ex isa Union{Int, Float64, Float32, Int32}
        return SEConst(Float64(ex))
    elseif ex isa Symbol
        return _resolve(ctx, ex)
    elseif ex isa Expr
        return _lower_expr(ctx, ex, depth)
    elseif ex isa LineNumberNode
        throw(SafeExprError("Only a single expression is allowed"))
    elseif ex isa AbstractString
        throw(SafeExprError("String literals are not allowed"))
    elseif ex isa QuoteNode
        throw(SafeExprError("Quoted symbols are not allowed"))
    end
    throw(SafeExprError("Unsupported literal `$(ex)` of type $(typeof(ex))"))
end

function _strip_dot(f::Symbol)
    s = String(f)
    return (startswith(s, ".") && length(s) > 1) ? Symbol(s[nextind(s, 1):end]) : f
end

function _lower_expr(ctx::_ParseCtx, ex::Expr, depth::Int)
    h = ex.head
    if h === :call
        fname = ex.args[1]
        fname isa Symbol || throw(SafeExprError("Only calls to named whitelisted functions are allowed"))
        fname = _strip_dot(fname)
        f = get(SAFE_FUNCTIONS, fname, nothing)
        f === nothing && throw(
            SafeExprError(
                "Function `$fname` is not allowed. Allowed: " *
                    join(sort!(String.(collect(keys(SAFE_FUNCTIONS)))), " ")
            )
        )
        args = SENode[_lower(ctx, a, depth + 1) for a in ex.args[2:end]]
        isempty(args) && throw(SafeExprError("`$fname` needs at least one argument"))
        return SECall(fname, f, args)
    elseif h === :. && length(ex.args) == 2 && ex.args[2] isa Expr && ex.args[2].head === :tuple
        # dotted call `f.(x, y)`
        fname = ex.args[1]
        fname isa Symbol || throw(SafeExprError("Only calls to named whitelisted functions are allowed"))
        return _lower_expr(ctx, Expr(:call, fname, ex.args[2].args...), depth)
    elseif h === :comparison
        # a < b <= c  ->  (a < b) && (b <= c)
        parts = ex.args
        node = nothing
        for i in 1:2:(length(parts) - 2)
            op = _strip_dot(parts[i + 1])
            f = get(SAFE_FUNCTIONS, op, nothing)
            (op isa Symbol && f !== nothing) || throw(SafeExprError("Comparison `$(parts[i + 1])` is not allowed"))
            c = SECall(op, f, SENode[_lower(ctx, parts[i], depth + 1), _lower(ctx, parts[i + 2], depth + 1)])
            node = node === nothing ? c : SEAnd(node, c)
        end
        return node
    elseif h === :&& || h === :.&&
        return SEAnd(_lower(ctx, ex.args[1], depth + 1), _lower(ctx, ex.args[2], depth + 1))
    elseif h === :|| || h === :.||
        return SEOr(_lower(ctx, ex.args[1], depth + 1), _lower(ctx, ex.args[2], depth + 1))
    elseif h === :if && length(ex.args) == 3
        args = SENode[_lower(ctx, a, depth + 1) for a in ex.args]
        return SECall(:ifelse, ifelse, args)
    elseif h === :ref
        base = ex.args[1]
        base isa Symbol || throw(SafeExprError("Indexing is only allowed on plain names, e.g. `u[1]`"))
        idxs = ex.args[2:end]
        all(i -> i isa Integer, idxs) || throw(SafeExprError("Indices must be integer literals, e.g. `u[1]`"))
        return _resolve(ctx, Symbol(string(base), "[", join(string.(idxs), ","), "]"))
    elseif h === :block
        throw(SafeExprError("Only a single expression is allowed"))
    elseif h in (:(=), :+=, :-=, :*=, :/=, :function, :->, :let, :local, :global)
        throw(SafeExprError("Assignments and definitions are not allowed"))
    elseif h === :.
        throw(SafeExprError("Field access (`a.b`) is not allowed"))
    elseif h === :$
        throw(SafeExprError("Interpolation is not allowed"))
    elseif h === :macrocall
        throw(SafeExprError("Macros are not allowed"))
    elseif h === :incomplete || h === :error
        throw(SafeExprError("Parse error: incomplete expression"))
    end
    throw(SafeExprError("Unsupported syntax `$(h)`"))
end

# The reason in a JuliaSyntax parse error ("ParseError:\n# Error @ …\nsrc\n#  └─┘ ── reason").
function _parse_reason(m::AbstractString)
    r = findlast("──", m)
    r === nothing && return String(m)
    return String(strip(m[nextind(m, last(r)):end]))
end

"""
    parse_safe_expr(expr_str, catalog::AbstractVector{SymbolDescriptor}) -> CompiledExpr

Parse and validate `expr_str`, resolving identifiers against `catalog` by `name`.
"""
function parse_safe_expr(expr_str::AbstractString, catalog::AbstractVector{SymbolDescriptor})
    src = strip(String(expr_str))
    isempty(src) && throw(SafeExprError("Expression is empty"))
    length(src) > _MAX_EXPR_CHARS && throw(SafeExprError("Expression is longer than $_MAX_EXPR_CHARS characters"))
    ex = try
        Meta.parse(src; raise = true)
    catch e
        msg = e isa Meta.ParseError ? _parse_reason(e.msg) : sprint(showerror, e)
        throw(SafeExprError("Parse error: " * join(filter(!isempty, strip.(split(msg, '\n'))), " ")))
    end
    cat = Dict{Symbol, SymbolDescriptor}()
    for d in catalog
        haskey(cat, d.name) || (cat[d.name] = d)
    end
    ctx = _ParseCtx(cat, SymbolDescriptor[], 0)
    root = _lower(ctx, ex, 0)
    return CompiledExpr(String(src), root, ctx.used)
end

# --- interpreter -------------------------------------------------------------------------

_tobool(x::Bool) = x
_tobool(x::Real) = !iszero(x) && !isnan(x)
_tobool(x::AbstractArray) = _tobool.(x)
_tobool(x) = throw(SafeExprError("Cannot interpret $(typeof(x)) as a condition"))

_ev(n::SEConst, lookup::F) where {F} = n.v
_ev(n::SESym, lookup::F) where {F} = lookup(n.desc)

function _ev(n::SECall, lookup::F) where {F}
    vals = Any[_ev(a, lookup) for a in n.args]
    if n.name === :ifelse
        length(vals) == 3 || throw(SafeExprError("`ifelse` needs 3 arguments"))
        vals[1] = _tobool(vals[1])
    elseif n.name === :!
        vals[1] = _tobool(vals[1])
    end
    return broadcast(n.f, vals...)
end

function _ev(n::SEAnd, lookup::F) where {F}
    a = _ev(n.a, lookup)
    a isa AbstractArray || _tobool(a) || return false
    b = _ev(n.b, lookup)
    return broadcast(&, _tobool(a), _tobool(b))
end

function _ev(n::SEOr, lookup::F) where {F}
    a = _ev(n.a, lookup)
    a isa AbstractArray || !_tobool(a) || return true
    b = _ev(n.b, lookup)
    return broadcast(|, _tobool(a), _tobool(b))
end

"""
    eval_compiled(cexpr::CompiledExpr, lookup) -> value

Interpret `cexpr`, fetching each referenced descriptor with `lookup(desc)`. Runtime failures
(domain errors, dimension mismatches) are rethrown as `SafeExprError`.
"""
function eval_compiled(c::CompiledExpr, lookup::F) where {F}
    try
        return _ev(c.root, lookup)
    catch e
        e isa SafeExprError && rethrow()
        e isa InterruptException && rethrow()
        msg = join(filter(!isempty, strip.(split(sprint(showerror, e), '\n'))), " ")
        throw(SafeExprError("Evaluation error in `$(c.source)`: " * msg))
    end
end

"""
    expr_truthy(value) -> Bool

Watchpoint semantics: a scalar is true when nonzero and not NaN; an array is true when any
element is.
"""
expr_truthy(x::Bool) = x
expr_truthy(x::Real) = _tobool(x)
expr_truthy(x::AbstractArray) = any(expr_truthy, x)
expr_truthy(x) = false
