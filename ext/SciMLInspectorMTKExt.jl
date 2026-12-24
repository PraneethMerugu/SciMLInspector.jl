"""
    SciMLInspectorMTKExt

ModelingToolkit integration (DESIGN.md §2, Milestone 2), loaded with `ModelingToolkitBase`
(and therefore with `ModelingToolkit`):

- the parameter catalog lists the model's declared parameters only (no internal
  `Initial(...)` initialization parameters);
- `tunable = false` metadata disables live steering of a parameter;
- `bounds` metadata sets the range of sliders on finished solutions;
- variable/parameter `description` and unit metadata become tooltips and labels;
- differential, algebraic, and observed equations appear in the sidebar "Model" section;
- exported scripts use symbolic maps (`remake(prob; p = [sys.α => 1.5])`), so they stay
  valid when the system's parameter ordering changes. Namespaced symbols (`sub₊k`) map to
  `sys.sub.k`, and namespaces define the structural parameter groups.
"""
module SciMLInspectorMTKExt

using ModelingToolkitBase: ModelingToolkitBase
using SciMLInspector: SciMLInspector, attempt
using SymbolicIndexingInterface: SymbolicIndexingInterface

const MB = ModelingToolkitBase

function SciMLInspector.system_parameters(sys::MB.AbstractSystem, target)
    return collect(MB.parameters(sys))
end

function SciMLInspector.symbol_tunable(sys::MB.AbstractSystem, sym, val)
    return val isa Real && MB.istunable(sym, true)
end

function SciMLInspector.symbol_metadata(sys::MB.AbstractSystem, sym)
    desc = MB.hasdescription(sym) ? String(MB.getdescription(sym)) : ""
    return (; description = desc, unit = _unit_string(sym))
end

function SciMLInspector.symbol_bounds(sys::MB.AbstractSystem, sym)
    # bounds can be arrays or expressions
    return attempt((-Inf, Inf), "the bounds of $sym") do
        lo, hi = MB.getbounds(sym)
        (Float64(lo), Float64(hi))
    end
end

function _unit_string(sym)
    # throws for units that do not fit together
    u = attempt(() -> MB.get_unit(sym), nothing, "the unit of $sym")
    (u === nothing || (u isa Number && isone(u))) && return ""
    s = string(u)
    return s in ("1", "1.0", "") ? "" : s
end

function SciMLInspector.symbol_code(sys::MB.AbstractSystem, sym)
    nm = attempt(() -> SymbolicIndexingInterface.getname(sym), nothing, "the name of $sym")
    nm === nothing && return nothing
    s = String(nm)
    parts = split(s, '₊')
    all(p -> Base.isidentifier(p), parts) || return nothing
    return "sys." * join(parts, ".")
end

const _DIFF = r"Differential\(([^,()]+)(?:, 1)?\)\(([^()]+)\(\1\)\)"

"""
    pretty_equation(s, iv) -> String

`Differential(t)(x(t)) ~ α*x(t)` → `dx/dt ~ α*x`.
"""
function pretty_equation(s::AbstractString, iv::AbstractString)
    s = replace(s, _DIFF => s"d\2/d\1")
    isempty(iv) || (s = replace(s, "($iv)" => ""))
    return s
end

function SciMLInspector.model_equations(sys::MB.AbstractSystem)
    # a system for a steady state has none
    iv = attempt(() -> string(MB.get_iv(sys)), "", "the independent variable")
    out = String[]
    for eq in MB.equations(sys)
        push!(out, pretty_equation(string(eq), iv))
    end
    for eq in MB.observed(sys)
        push!(out, pretty_equation(string(eq), iv) * "   (observed)")
    end
    return out
end

end
