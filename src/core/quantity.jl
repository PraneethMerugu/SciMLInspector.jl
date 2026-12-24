# What a plot shows: a named symbol of the run or an expression over them.

"""
    AbstractQuantity

Something a plot can show for one frame of a run. Methods: `quantity_label` and
`quantity_value`.
"""
abstract type AbstractQuantity end

"""
    quantity_label(q) -> String
"""
function quantity_label end

"""
    quantity_value(q, adapter, frame)
"""
function quantity_value end

"""
    SymbolQuantity(desc)
"""
struct SymbolQuantity <: AbstractQuantity
    desc::SymbolDescriptor
end
quantity_label(q::SymbolQuantity) = q.desc.label
quantity_value(q::SymbolQuantity, a::AbstractRunAdapter, frame::Integer) = evaluate_symbol(a, q.desc, frame)

"""
    ExprQuantity(cexpr)
"""
struct ExprQuantity <: AbstractQuantity
    expr::CompiledExpr
end
quantity_label(q::ExprQuantity) = q.expr.source
quantity_value(q::ExprQuantity, a::AbstractRunAdapter, frame::Integer) = evaluate_expr(a, q.expr, frame)

"""
    quantity(adapter, spec) -> AbstractQuantity

Resolve a serializable name: a `Symbol` names a symbol of the run, a `String` is a safe
expression.
"""
function quantity(a::AbstractRunAdapter, name::Symbol)
    i = findfirst(d -> d.name === name, inspectable_symbols(a))
    i === nothing && throw(ArgumentError("unknown symbol `$name`"))
    return SymbolQuantity(inspectable_symbols(a)[i])
end
quantity(a::AbstractRunAdapter, expr::AbstractString) = ExprQuantity(compile_symbolic_expr(a, expr))
quantity(::AbstractRunAdapter, q::AbstractQuantity) = q
