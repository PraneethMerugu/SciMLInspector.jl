# ModelingToolkit fixtures shared by test_mtk.jl and the browser fixture server.
module MTKModels

using ModelingToolkitBase: Pre, System, mtkcompile, @parameters, @variables, @named, t_nounits, D_nounits

export mtk_lv, mtk_nested, mtk_dae, mtk_bound, mtk_ball

const MTK_t = t_nounits
const MTK_D = D_nounits

function mtk_lv()
    @parameters α = 1.5 [description = "prey growth rate"] β = 1.0 γ = 3.0 δ = 1.0 [tunable = false]
    @variables x(MTK_t) = 1.0 [description = "prey"] y(MTK_t) = 1.0 z(MTK_t)
    eqs = [MTK_D(x) ~ α * x - β * x * y, MTK_D(y) ~ -γ * y + δ * x * y, z ~ x + y]
    @named lv = System(eqs, MTK_t)
    return mtkcompile(lv)
end

function mtk_nested()
    function decay(; name, k0 = 0.5)
        @parameters k = k0 [description = "decay rate"]
        @variables u(MTK_t) = 1.0
        return System([MTK_D(u) ~ -k * u], MTK_t; name)
    end
    @named a = decay()
    @named b = decay(k0 = 1.5)
    @parameters g = 2.0 [description = "coupling gain"] c = 1.0 [tunable = false, description = "relaxation rate"]
    @variables w(MTK_t) = 0.0 [description = "difference signal"] s(MTK_t)
    eqs = [MTK_D(w) ~ g * (a.u - b.u) - c * w, s ~ a.u + b.u]
    @named top = System(eqs, MTK_t; systems = [a, b])
    return mtkcompile(top)
end

# mass-matrix DAE: the cubic constraint keeps z as an algebraic state
function mtk_dae()
    @parameters a = 0.5 k = 2.0
    @variables x(MTK_t) = 1.0 z(MTK_t)
    @named dae = System([MTK_D(x) ~ -a * x + 0.1z, 0 ~ z^3 + z - k * x], MTK_t)
    return mtkcompile(dae)
end

# the initial value of x is a parameter, and two parameters have bounds
function mtk_bound()
    @parameters k = 1.0 [bounds = (0.5, 4.0)] x0 = 2.0 r = 0.1 [bounds = (1.0e-4, 1.0)]
    @variables x(MTK_t) = x0 y(MTK_t) = 1.0
    @named bound = System([MTK_D(x) ~ -k * x, MTK_D(y) ~ x - r * y], MTK_t)
    return mtkcompile(bound)
end

# an event that is part of the model
function mtk_ball()
    @parameters g = 9.8
    @variables x(MTK_t) = 10.0 v(MTK_t) = 0.0
    @named ball = System([MTK_D(x) ~ v, MTK_D(v) ~ -g], MTK_t; continuous_events = [[x ~ 0] => [v ~ -0.9Pre(v)]])
    return mtkcompile(ball)
end

end
