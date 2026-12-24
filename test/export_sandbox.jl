"""Run an exported script (without the plotting part) in a fresh module with `prob` (and `sys`, for
symbolic-map exports, and `options`) bound."""
function run_script(script, prob; sys = nothing, options = nothing)
    m = Module(:ExportSandbox)
    Core.eval(m, :(using SciMLBase, OrdinaryDiffEqTsit5, StochasticDiffEq))
    Core.eval(m, :(prob = $prob))
    options === nothing || Core.eval(m, :(options = $options))
    sys === nothing || Core.eval(m, :(sys = $sys))
    Base.include_string(m, script, "exported_script.jl")
    return m
end
