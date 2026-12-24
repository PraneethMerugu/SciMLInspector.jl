# SII-backed symbol catalog shared by solution and integrator adapters.
#
# Keys stored in `SymbolDescriptor.key`:
#   :state       -> SII symbol (symbolic systems) or `Int` linear index (plain problems)
#   :observed    -> SII symbol
#   :parameter   -> `ParamKey`
#   :independent -> `:t` sentinel
#   :field       -> `:u` sentinel (the whole array state)
#   :derived     -> `(:reduce, f::Symbol)` reduction of the field state
#   :element     -> `Int` linear index (expression-only access into large states)

"""
    ParamKey(mode, ref)

How a parameter is read and written: `mode = :sii` (`ref` is an SII symbol, use
`getp`/`setp`), `:index` (`ref::Int` into a vector/tuple `p`), `:field` (`ref::Symbol` of a
`NamedTuple` `p`), or `:scalar` (`p` itself is a number).
"""
struct ParamKey
    mode::Symbol
    ref::Any
end

Base.:(==)(a::ParamKey, b::ParamKey) = a.mode === b.mode && isequal(a.ref, b.ref)
Base.hash(k::ParamKey, h::UInt) = hash((k.mode, k.ref), h)

const FIELD_MIN_LENGTH = 33  # vectors longer than this without names are shown as 1-D fields

function _sym_name(s)
    if s isa Symbol
        return s
    end
    n = attempt(() -> SII.getname(s), nothing, "the name of $s")
    n isa Symbol && return n
    return Symbol(replace(string(s), "(t)" => ""))
end

function _sorted_by_index(@nospecialize(target), syms, indexer)
    isempty(syms) && return Any[]
    idx = Any[attempt(() -> indexer(target, s), nothing, "the index of $s") for s in syms]
    if all(i -> i isa Integer, idx)
        return Any[syms[i] for i in sortperm(Int.(idx))]
    end
    return Any[s for s in syms]
end

_problem_u0(prob) = prob === nothing ? nothing : (hasproperty(prob, :u0) ? prob.u0 : nothing)
_problem_p(prob) = prob === nothing ? SciMLBase.NullParameters() : (hasproperty(prob, :p) ? prob.p : SciMLBase.NullParameters())

"""
    is_field_state(u) -> Bool

Array-valued states (ndims >= 2) and long unnamed vectors are rendered as fields.
"""
is_field_state(u::AbstractArray{<:Number}) = ndims(u) >= 2
is_field_state(::Any) = false
_long_vector(u) = u isa AbstractVector{<:Number} && length(u) >= FIELD_MIN_LENGTH

# --- symbolic-system hooks -----------------------------------------------------------------
# Generic defaults; `SciMLInspectorMTKExt` adds methods for ModelingToolkit systems. Hooks
# dispatch on the innermost symbolic container (`symbolic_root`), so the core package needs
# no ModelingToolkit dependency.

"""
    symbolic_root(target)

Innermost symbolic container of an SII value provider (solution -> problem -> function ->
system), e.g. a ModelingToolkit `System` or a `SymbolCache`. `nothing` stays `nothing`.
"""
function symbolic_root(target)
    c = target
    for _ in 1:8
        c === nothing && return nothing
        nc = attempt(() -> SII.symbolic_container(c), nothing, "the symbolic container")
        (nc === c || nc === nothing) && return c
        c = nc
    end
    return c
end

"""
    system_parameters(root, target) -> Vector

Parameter symbols shown in the catalog. Default: `SII.parameter_symbols(target)`. The MTK
extension restricts this to the model's declared parameters (dropping internal
initialization parameters such as `Initial(x(t))`).
"""
system_parameters(root, target) = SII.parameter_symbols(target)

"""
    symbol_tunable(root, sym, value) -> Bool

Whether a parameter may be changed by live steering. Default: real-valued parameters. The MTK
extension also honors `tunable = false` metadata.
"""
symbol_tunable(root, sym, val) = val isa Real

"""
    symbol_metadata(root, sym) -> (; description::String, unit::String)
"""
symbol_metadata(root, sym) = (; description = "", unit = "")

"""
    symbol_bounds(root, sym) -> Tuple{Float64, Float64}

The range the model allows for a parameter or state; `(-Inf, Inf)` when it gives none.
"""
symbol_bounds(root, sym) = (-Inf, Inf)

"""
    model_equations(root) -> Vector{String}

Human-readable model equations (differential, algebraic, and observed). Default: none.
"""
model_equations(root) = String[]

"""
    symbol_code(root, sym) -> Union{Nothing, String}

Julia code referring to `sym` in an exported script (e.g. `"sys.α"`), or `nothing` when
symbols cannot be referenced symbolically.
"""
symbol_code(root, sym) = nothing

"""
    parameter_group(name::Symbol) -> String

Structural group of a (possibly namespaced) symbol: the subsystem path before the last `₊`
(ModelingToolkit's namespace separator), or `""` at the top level.
"""
function parameter_group(name::Symbol)
    s = String(name)
    i = findlast('₊', s)
    return i === nothing ? "" : replace(s[1:prevind(s, i)], "₊" => ".")
end

function _with_metadata(root, sym, name::Symbol, key, kind::Symbol; kw...)
    md = attempt(() -> symbol_metadata(root, sym), (; description = "", unit = ""), "the metadata of $name")
    return SymbolDescriptor(name, key, kind; description = md.description, unit = md.unit, kw...)
end

function _parameter_descriptors(@nospecialize(target), p)
    out = SymbolDescriptor[]
    root = symbolic_root(target)
    psyms = attempt(() -> system_parameters(root, target), Any[], "the list of parameters")
    if !isempty(psyms)
        for s in _sorted_by_index(target, psyms, SII.parameter_index)
            val = try
                SII.getp(target, s)(target)
            catch e
                e isa InterruptException && rethrow()
                @warn "SciMLInspector cannot read the parameter $s and leaves it out" exception = e maxlog = 1 _id = Symbol(s)
                continue
            end
            nm = _sym_name(s)
            tun = attempt(() -> symbol_tunable(root, s, val), val isa Real, "whether $nm is tunable")
            push!(out, _with_metadata(root, s, nm, ParamKey(:sii, s), :parameter; tunable = tun))
        end
        return out
    end
    if p isa NamedTuple
        for (k, v) in pairs(p)
            v isa Number || continue
            push!(out, SymbolDescriptor(k, ParamKey(:field, k), :parameter; tunable = v isa Real))
        end
    elseif p isa Union{AbstractVector{<:Number}, Tuple{Vararg{Number}}}
        for i in eachindex(p)
            push!(out, SymbolDescriptor(Symbol("p[$i]"), ParamKey(:index, i), :parameter; tunable = p[i] isa Real))
        end
    elseif p isa Number
        push!(out, SymbolDescriptor(:p, ParamKey(:scalar, nothing), :parameter; tunable = p isa Real))
    end
    return out
end

function _independent_name(target)
    ivs = attempt(() -> SII.independent_variable_symbols(target), Any[], "the independent variable")
    return isempty(ivs) ? :t : _sym_name(first(ivs))
end

"""
    sciml_catalog(target, u0, p) -> Vector{SymbolDescriptor}

Build the inspectable-symbol catalog of an SII value provider (`ODESolution`, integrator,
problem). `u0`/`p` give the state/parameter shapes for plain (non-symbolic) problems.
"""
function sciml_catalog(@nospecialize(target), u0, p)
    out = SymbolDescriptor[]
    root = symbolic_root(target)
    push!(out, SymbolDescriptor(_independent_name(target), :t, :independent))
    vsyms = attempt(() -> SII.variable_symbols(target), Any[], "the list of states")
    if !isempty(vsyms)
        for s in _sorted_by_index(target, vsyms, SII.variable_index)
            push!(out, _with_metadata(root, s, _sym_name(s), s, :state))
        end
        allv = attempt(() -> SII.all_variable_symbols(target), Any[], "the list of observed quantities")
        seen = Set{Symbol}(d.name for d in out)
        for s in allv
            nm = _sym_name(s)
            nm in seen && continue
            push!(seen, nm)
            push!(out, _with_metadata(root, s, nm, s, :observed))
        end
    elseif is_field_state(u0) || _long_vector(u0)
        push!(out, SymbolDescriptor(:u, :u, :field; label = "u (field)"))
        # labels are the names an expression uses (`u_mean`, not `mean(u)`, which SafeExpr rejects)
        for (f, desc) in ((:mean, "mean of u over the field"), (:min, "minimum of u over the field"),
                (:max, "maximum of u over the field"), (:norm, "Euclidean norm ‖u‖₂ of the field"))
            nm = Symbol("u_", f)
            push!(out, SymbolDescriptor(nm, (:reduce, f), :derived; label = String(nm), description = desc))
        end
        if u0 isa AbstractVector
            for i in eachindex(u0)
                push!(out, SymbolDescriptor(Symbol("u[$i]"), i, :element))
            end
        end
    elseif u0 isa AbstractVector{<:Number}
        for i in eachindex(u0)
            push!(out, SymbolDescriptor(Symbol("u[$i]"), i, :state))
        end
    elseif u0 isa Number
        push!(out, SymbolDescriptor(:u, 1, :state))
    end
    append!(out, _parameter_descriptors(target, p))
    return out
end

# --- value access ------------------------------------------------------------------------

function _reduce_field(u, f::Symbol)
    isempty(u) && return NaN
    eltype(u) <: Complex && return _reduce_field(f === :norm ? abs.(u) : real.(u), f)
    f === :mean && return sum(Float64, u) / length(u)
    f === :min && return Float64(minimum(u))
    f === :max && return Float64(maximum(u))
    f === :norm && return sqrt(sum(x -> Float64(x)^2, u))
    throw(ArgumentError("unknown reduction $f"))
end

"""
    param_value(target, p, key::ParamKey)

Read a parameter from parameter object `p` (with `target` the SII index provider).
"""
function param_value(target, p, key::ParamKey)
    m = key.mode
    m === :sii && return SII.getp(target, key.ref)(SII.ProblemState(; p = p))
    m === :index && return p[key.ref]
    m === :field && return getproperty(p, key.ref)
    m === :scalar && return p
    throw(ArgumentError("unknown ParamKey mode $m"))
end

"""
    value_from_snapshot(target, desc, u, p, t)

Evaluate `desc` from a raw `(u, p, t)` snapshot. Used for live histories.
"""
function value_from_snapshot(target, d::SymbolDescriptor, u, p, t)
    k = d.kind
    if k === :independent
        return t
    elseif k === :state || k === :element
        d.key isa Integer && return u[d.key]
        return SII.getsym(target, d.key)(SII.ProblemState(; u = u, p = p, t = t))
    elseif k === :observed
        return SII.getsym(target, d.key)(SII.ProblemState(; u = u, p = p, t = t))
    elseif k === :parameter
        return param_value(target, p, d.key)
    elseif k === :field
        return u
    elseif k === :derived
        return _reduce_field(u, d.key[2])
    end
    throw(ArgumentError("cannot evaluate symbol of kind :$k"))
end

"""
    set_param(p, key::ParamKey, val) -> p′

Out-of-place parameter update for non-SII parameter containers (returns a new object for
`NamedTuple`/`Tuple`/scalar, mutates and returns vectors).
"""
function set_param(p, key::ParamKey, val)
    m = key.mode
    if m === :index
        if p isa AbstractVector
            v = convert(eltype(p), val)
            ismutable(p) || _has_items(p) || return Base.setindex(p, v, key.ref)      # a static vector
            p[key.ref] = v
            return p
        end
        return ntuple(i -> i == key.ref ? convert(typeof(p[i]), val) : p[i], length(p))
    elseif m === :field
        old = getproperty(p, key.ref)
        return merge(p, NamedTuple{(key.ref,)}((convert(typeof(old), val),)))
    elseif m === :scalar
        return convert(typeof(p), val)
    end
    throw(ArgumentError("set_param does not handle ParamKey mode $m"))
end

# Curves need real numbers: of a complex one they show the real part, and its label says so.
_scalar_float(x::Real) = Float64(x)
_scalar_float(x::Complex) = Float64(real(x))
_real_part(u) = u
_real_part(u::AbstractArray{<:Complex}) = real.(u)

function _name_real_parts(cat::Vector{SymbolDescriptor}, u0)
    (u0 isa Complex || (u0 isa AbstractArray && eltype(u0) <: Complex)) || return cat
    return map(cat) do d
        d.kind in (:state, :element, :field, :derived) && d.key != (:reduce, :norm) || return d
        how = d.kind in (:field, :derived) ? "" : " For another curve use an expression: `imag($(d.name))`, `abs($(d.name))` or `angle($(d.name))`."
        note = "Complex: plots show the real part." * how
        SymbolDescriptor(d.name, d.key, d.kind; label = "Re $(d.label)", description = isempty(d.description) ? note : "$(d.description). $note", d.unit, d.tunable)
    end
end
_scalar_float(x) = NaN
