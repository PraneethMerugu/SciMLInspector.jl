# Zero-dependency host-notebook hooks via `task_local_storage(:slate_ctx)` (DESIGN.md §2).
# A host (KaimonSlate or any other) may inject a NamedTuple or Dict with optional keys:
#   theme    :: Symbol/String  (:dark / :light) or an InspectorTheme
#   width    :: Integer        host column width in px (figure width is clamped to it)
#   cleanup  :: Function       registers a zero-arg cleanup callback for the cell
#   progress :: Function       (msg::String, frac::Float64) -> nothing

slate_context() = get(task_local_storage(), :slate_ctx, nothing)
in_slate_cell() = slate_context() !== nothing

function _ctx_get(ctx, key::Symbol, default = nothing)
    ctx === nothing && return default
    ctx isa NamedTuple && return hasproperty(ctx, key) ? getproperty(ctx, key) : default
    ctx isa AbstractDict && return get(ctx, key, get(ctx, String(key), default))
    return default
end

# Host API installed by SciMLInspectorSlateExt (SlateExtensionsBase accessors). Each entry has
# the same shape as the corresponding context field, so without the extension the context is
# read directly:
#   bind_names()        -> names of the notebook's declared controls
#   bind_value(n)       -> current value of control `n`
#   on_bind(n, f)       -> run `f(value)` when control `n` changes; returns a function that stops this
#   cleanup(f)          -> run `f` when the cell re-runs or is deleted
#   bind_domain(n)      -> every value control `n` can take (a vector), or nothing
const HOST_API = Ref{Any}(nothing)

function _host_fn(key::Symbol)
    api = HOST_API[]
    api !== nothing && hasproperty(api, key) && return getproperty(api, key)
    return _ctx_get(slate_context(), key)
end

function register_host_cleanup!(fn)
    cb = _host_fn(:cleanup)
    cb === nothing || cb(fn)
    return nothing
end

"""
    host_bind_names() -> Vector{Symbol}

Names of the controls declared by the host notebook (empty outside a host cell).
"""
function host_bind_names()
    f = _host_fn(:bind_names)
    f === nothing && return Symbol[]
    return attempt(() -> Symbol[Symbol(x) for x in f()], Symbol[], "the controls of the notebook")
end

"""
    host_bind_observable(name) -> Observable | nothing

The host control `name` as an Observable (cell-local in KaimonSlate), or `nothing`.
"""
function host_bind_observable(name)
    value, on_bind = _host_fn(:bind_value), _host_fn(:on_bind)
    (value === nothing || on_bind === nothing) && return nothing
    o = Observable{Any}(nothing)
    register_host_cleanup!(on_bind(Symbol(name), v -> (o[] = v; nothing)))
    o[] = value(Symbol(name))
    return o
end

"""
    host_bind_domain(name) -> Vector | nothing

The values host control `name` can take, in the control's own types (for example `Int` for an
integer slider), or `nothing` when the domain is unknown, not finite, or not numeric.
"""
function host_bind_domain(name)
    f = _host_fn(:bind_domain)
    f === nothing && return nothing
    d = attempt(() -> f(Symbol(name)), nothing, "the values of the control $name")
    (d isa AbstractVector && !isempty(d)) || return nothing
    all(x -> x isa Real && !(x isa Bool) && isfinite(x), d) || return nothing
    return collect(Any, d)
end

"""
    ParamBinding(param, control, obs, domain = nothing, write = nothing)

A live parameter steered by a control: `obs` (the control's Observable) drives the parameter. The inspector
writes back with `write(value)`, or for the control `control` of a host with `set_bind(control, value)` when
given. `domain` lists the values the control can take; write-back only ever sends one of them.
"""
struct ParamBinding
    param::Symbol
    control::Symbol
    obs::Observables.AbstractObservable
    domain::Union{Nothing, Vector{Any}}
    write::Any
end
ParamBinding(param, control, obs, domain = nothing) = ParamBinding(param, control, obs, domain, nothing)

# The control value matching `v` exactly (up to rounding), or `nothing` when the control cannot
# show `v`. Without a known domain any finite value that fits the type of the Observable is passed through.
function bind_value_for(b::ParamBinding, v::Real)
    b.domain === nothing && return _fitting(eltype(b.obs), v)
    k = argmin(abs.(Float64.(b.domain) .- v))
    x = b.domain[k]
    return abs(Float64(x) - v) <= 1.0e-9 * max(1.0, abs(v)) ? x : nothing
end

function _fitting(::Type{T}, v::Real) where {T}
    v isa T && return v
    x = attempt(() -> convert(T, v), nothing, "$v as a $T")
    return x !== nothing && isapprox(Float64(x), v; rtol = 1.0e-6) ? x : nothing
end

_domain_summary(::Nothing, ::Type{T}) where {T} = T <: Integer ? "whole numbers" : "values of type $T"
_domain_summary(dom, ::Type) = _domain_summary(dom)
function _domain_summary(dom)
    f = Float64.(dom)
    lo, hi = extrema(f)
    length(f) > 2 || return "$(_fmt(lo)) or $(_fmt(hi))"
    st = f[2] - f[1]
    return all(x -> isapprox(x, st; rtol = 1.0e-6), diff(f)) ?
        "$(_fmt(lo)):$(_fmt(st)):$(_fmt(hi))" : "$(length(f)) values in [$(_fmt(lo)), $(_fmt(hi))]"
end

"""
    bind_note(b, v) -> String

Empty when control `b` can show `v`; otherwise a short note that the control was left as is.
"""
function bind_note(b::ParamBinding, v::Real)
    bind_value_for(b, v) === nothing || return ""
    return "$(b.control) only takes $(_domain_summary(b.domain, eltype(b.obs))): the control keeps its value"
end

_bind_candidates(d::SymbolDescriptor) = unique([d.name, Symbol(d.label), Symbol(replace(String(d.name), "₊" => "_"))])

"""
    resolve_bindings(adapter, bind) -> Vector{ParamBinding}

`bind = :auto` binds every tunable parameter whose name matches a declared host control; `nothing` disables
binding. `bind` may also be pairs, a Dict or a NamedTuple `param => control`, where `control` is

- the name of a host control (KaimonSlate `@bind`);
- a widget with a `value` Observable, such as `Bonito.Slider` or a slider of BonitoBook's `Components`. The
  parameter takes its value, and an edit in the inspector moves the widget if it has that value;
- an Observable holding a number, such as `slider.value`. It works in both directions too, but Bonito draws a
  slider from its position, so the thumb stays where it is when only its `value` is set.
"""
function resolve_bindings(adapter, bind)
    bind === nothing && return ParamBinding[]
    params = [d for d in inspectable_symbols(adapter) if d.kind === :parameter && d.tunable]
    pairs_ = Pair{Symbol, Symbol}[]
    out = ParamBinding[]
    if bind === :auto
        names = Set(host_bind_names())
        isempty(names) && return ParamBinding[]
        for d in params
            i = findfirst(in(names), _bind_candidates(d))
            i === nothing || push!(pairs_, d.name => _bind_candidates(d)[i])
        end
    else
        for (k, v) in (bind isa Pair ? (bind,) : bind isa NamedTuple ? pairs(bind) : bind)
            any(d -> d.name === Symbol(k), params) ||
                throw(ArgumentError("bind: `$(k)` is not a tunable parameter"))
            if !(v isa Union{Symbol, AbstractString})
                push!(out, control_binding(Symbol(k), v))
                continue
            end
            in_slate_cell() && !(Symbol(v) in host_bind_names()) &&
                throw(ArgumentError("bind: the notebook has no control `$(v)`; declare it with `@bind $(v) …` in an earlier cell"))
            push!(pairs_, Symbol(k) => Symbol(v))
        end
    end
    for (p, c) in pairs_
        o = host_bind_observable(c)
        o === nothing || push!(out, ParamBinding(p, c, o, host_bind_domain(c)))
    end
    return out
end

# A widget or Observable given directly. Widgets are recognized by their fields, because BonitoBook has types of
# its own beside Bonito's. A slider is moved by its `index`; its `value` only follows.
function control_binding(param::Symbol, control)
    widget = hasproperty(control, :value)      # Bonito's widgets are Observables too, so the type does not tell
    obs = widget ? control.value : control
    obs isa Observables.AbstractObservable ||
        throw(ArgumentError("bind: `$param` needs the name of a control, a widget or an Observable, not a $(typeof(control))"))
    v = obs[]
    v isa Real && !(v isa Bool) && isfinite(v) || throw(ArgumentError("bind: the control of `$param` must hold a finite number, not $(repr(v))"))
    set!(x) = (obs[] == x || (obs[] = x); nothing)
    widget || return ParamBinding(param, :observable, obs, nothing, set!)
    name = Symbol(lowercase(string(nameof(typeof(control)))))
    is(k) = hasproperty(control, k) && getproperty(control, k) isa Observables.AbstractObservable
    is(:values) && is(:index) && control.values[] isa AbstractVector{<:Real} || return ParamBinding(param, name, obs, nothing, set!)
    move!(x) = (i = findfirst(==(x), control.values[]); i === nothing || (control.index[] = i; set!(x)); nothing)
    return ParamBinding(param, name, obs, collect(Any, control.values[]), move!)
end

# Theme used inside a host cell when neither the caller nor the host context names one
# (set by SciMLInspectorSlateExt to KaimonSlate's default palette).
const HOST_DEFAULT_THEME = Ref{Any}(nothing)

"""
    host_theme(requested) -> theme

An explicitly requested theme wins; otherwise the host context's `theme`, then the host
default theme inside a host cell, then `:dark`.
"""
function host_theme(requested)
    requested === nothing || return requested
    t = _ctx_get(slate_context(), :theme, nothing)
    t === nothing || return t
    in_slate_cell() && HOST_DEFAULT_THEME[] !== nothing && return HOST_DEFAULT_THEME[]
    return :dark
end

function host_width(default::Integer)
    w = _ctx_get(slate_context(), :width, nothing)
    w isa Integer && w > 200 && return min(Int(default), Int(w) - 380)
    return Int(default)
end

"""
    emit_progress(msg, frac; id = :sciml_inspector)

Report progress as a standard `ProgressLogging`-style log record (`LogLevel(-1)` with
`progress` and `_id` keys), plus the host context's `progress` callback when present.
"""
function emit_progress(msg::AbstractString, frac::Real; id = :sciml_inspector)
    f = clamp(Float64(frac), 0.0, 1.0)
    cb = _ctx_get(slate_context(), :progress)
    cb === nothing || cb(String(msg), f)
    Logging.@logmsg Logging.LogLevel(-1) String(msg) _id = id progress = f
    return nothing
end
