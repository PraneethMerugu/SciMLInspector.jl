# A stand-in for a package with a cell model: labelled cells on a small lattice that grow, move, divide and
# leave. It uses public names of the inspector only (test_plugin.jl checks that). Guide: docs/src/extending.md.
module CellFixture

using CommonSolve: CommonSolve
using Makie: Makie, on
using SciMLBase: SciMLBase
using SciMLInspector

const SI = SciMLInspector

export CellProblem, CellMC, CellRun, CellSelection, LatticeSpec, RemoveCellTool

# --- the model, which knows nothing about the inspector ------------------------------------------------

"""Site `(i, j)` belongs to cell `u0[i, j]`, or to none (0). Cell `c` divides into the cells `2c` and `2c + 1`."""
struct CellProblem <: SciMLBase.AbstractDiscreteProblem{Matrix{Int}, Int, true}
    u0::Matrix{Int}
    tspan::Tuple{Int, Int}
    p::@NamedTuple{divide::Float64}     # volume at which a cell divides
end
const FOUNDERS = 4:7
function CellProblem(; n = 16, tspan = (0, 40), divide = 14)
    u0, a, b = zeros(Int, n, n), n ÷ 4, 3n ÷ 4
    for (c, i, j) in zip(FOUNDERS, (a, b, b, a), (a, a, b, b))
        u0[i:(i + 1), j:(j + 1)] .= c
    end
    return CellProblem(u0, tspan, (; divide = Float64(divide)))
end
SciMLBase.remake(prob::CellProblem; u0 = prob.u0, tspan = prob.tspan, p = prob.p) = CellProblem(copy(u0), Int.(tspan), p)

struct CellMC end                       # the algorithm

# The live run. The inspector steers any `DEIntegrator` with the fields `u`, `p`, `t`, `dt`, `alg` and `sol.prob`.
mutable struct CellSim <: SciMLBase.DEIntegrator{CellMC, true, Matrix{Int}, Int}
    u::Matrix{Int}
    p::@NamedTuple{divide::Float64}
    t::Int
    dt::Int
    alg::CellMC
    sol::@NamedTuple{prob::CellProblem}
end
CommonSolve.init(prob::CellProblem, alg::CellMC; kwargs...) = CellSim(copy(prob.u0), prob.p, prob.tspan[1], 1, alg, (; prob))
SciMLBase.derivative_discontinuity!(::CellSim, ::Bool) = nothing
SciMLBase.reinit!(s::CellSim, u; t0, kwargs...) = (s.u = copy(u); s.t = Int(t0); s)

const DIRECTIONS = CartesianIndex.([(1, 0), (0, 1), (-1, 0), (0, -1)])
function CommonSolve.step!(s::CellSim)
    s.t += 1
    u = s.u
    for c in sort!(setdiff(u, 0))
        sites, d = findall(==(c), u), DIRECTIONS[mod1(c + c ÷ 4, 4)]
        if iseven(s.t)                  # move, unless another cell is in the way; what leaves the lattice is lost
            if all(I -> get(u, I + d, 0) in (0, c), sites)
                u[sites] .= 0
                foreach(I -> checkbounds(Bool, u, I + d) && (u[I + d] = c), sites)
            end
        else                            # grow into a free neighbor of each second site
            for I in sites[1:2:end], e in DIRECTIONS
                get(u, I + e, -1) == 0 && (u[I + e] = c; break)
            end
        end
        sites = findall(==(c), u)
        length(sites) < 3 && (u[sites] .= 0)                    # too small to live
        length(sites) >= s.p.divide || continue
        u[sites] .= 2c
        u[sites[(end ÷ 2 + 1):end]] .= 2c + 1
    end
    return s
end

struct CellRun
    prob::CellProblem
    t::Vector{Int}                      # Monte Carlo steps
    u::Vector{Matrix{Int}}
end
function CommonSolve.solve(prob::CellProblem, alg::CellMC; callback = nothing, kwargs...)
    s = CommonSolve.init(prob, alg)
    run = CellRun(prob, [s.t], [copy(s.u)])
    while s.t < prob.tspan[2]
        CommonSolve.step!(s)
        callback === nothing || !callback.condition(s.u, s.t, s) || callback.affect!(s)
        push!(run.t, s.t)
        push!(run.u, copy(s.u))
    end
    return run
end
count_cells(u) = length(setdiff(u, 0))
mean_volume(u) = count(!iszero, u) / max(count_cells(u), 1)
Base.getindex(run::CellRun, name::Symbol) = map(name === :cells ? count_cells : mean_volume, run.u)

# --- 1. the run ----------------------------------------------------------------------------------------

struct CellAdapter <: AbstractRunAdapter; run::CellRun; end
SI.inspect(run::CellRun, more::CellRun...; kwargs...) = inspect(CellAdapter(run), CellAdapter.(more)...; kwargs...)
SI.frame_count(a::CellAdapter) = length(a.run.t)
SI.run_times(a::CellAdapter) = a.run.t      # integers: a step clock
SI.time_label(::CellAdapter) = "MCS"
SI.state_at(a::CellAdapter, i::Integer) = a.run.u[i]
SI.inspectable_symbols(::CellAdapter) = [
    SymbolDescriptor(:cells, count_cells, :observed; label = "number of cells"),
    SymbolDescriptor(:volume, mean_volume, :observed; label = "mean cell volume", unit = "sites"),
    SymbolDescriptor(:divide, :divide, :parameter; label = "division volume", unit = "sites"),
]
SI.evaluate_symbol(a::CellAdapter, d::SymbolDescriptor, i::Integer; entity = nothing) =
    d.kind === :parameter ? getproperty(a.run.prob.p, d.key) : d.key(a.run.u[i])
function SI.domain_diagnostics(a::CellAdapter, i::Integer; entity = nothing)
    n = count_cells(a.run.u[i])
    return [DiagnosticItem(n == 0 ? :warn : :ok, "cells", n == 0 ? "no cells are left" : "$n of $(count_cells(a.run.u[1])) at the start")]
end

# The code that computes a run again. The run is deterministic, so that is exact.
SI.run_faithfulness(::CellAdapter) = SI.Faithfulness(SI.Exact)
SI.export_packages(::SI.AbstractItem, ::CellAdapter) = ["CellFixture"]
function SI.export_solve(io::IO, ::SI.AbstractItem, a::CellAdapter)
    prob = a.run.prob
    println(io, "prob_export = remake(prob; u0 = $(prob.u0), tspan = $(prob.tspan), p = $(prob.p))")
    println(io, "sol = solve(prob_export, CellMC())")
    return true
end

# --- 2. what can be selected ---------------------------------------------------------------------------

struct CellSelection <: SI.AbstractEntitySelection
    item::Symbol
    cell::Int
end
# A cell that divided is followed to its first daughter; one that left the lattice is absent.
function SI.resolve(s::CellSelection, a::AbstractRunAdapter, cursor::SI.AbstractCursor)
    i, c = SI.frame_at(a, cursor), s.cell
    i === nothing && return SI.Resolution(:absent, s)
    u = SI.state_at(a, i)
    while c <= maximum(u)
        c in u && return SI.Resolution(c == s.cell ? :present : :moved, CellSelection(s.item, c))
        c *= 2
    end
    return SI.Resolution(:absent, s)
end
function SI.selection_summary(s::CellSelection, a::AbstractRunAdapter, cursor::SI.AbstractCursor)
    i = SI.frame_at(a, cursor)
    n = i === nothing ? 0 : count(==(s.cell), SI.state_at(a, i))
    return "$(s.item) · cell $(s.cell) · " * (n == 0 ? "not on the lattice" : "$n sites")
end
function SI.selection_series(s::CellSelection, a::AbstractRunAdapter)
    n = [count(==(s.cell), SI.state_at(a, i)) for i in 1:SI.frame_count(a)]
    return (; label = "volume of cell $(s.cell)", t = Float64.(SI.run_times(a)), y = [k == 0 ? NaN : Float64(k) for k in n], gaps = findall(iszero, n))
end
SI.retarget(s::CellSelection, item::Symbol) = CellSelection(item, s.cell)

# --- 3. a plot -----------------------------------------------------------------------------------------

"""The lattice, with the cells colored by `encoding`: `:volume` or `:origin`."""
Base.@kwdef struct LatticeSpec <: AbstractPlotSpec
    encoding::Symbol = :volume
end
SI.plot_kinds(::CellAdapter) = Type{<:AbstractPlotSpec}[LatticeSpec, TimeseriesSpec]
SI.plot_label(::Type{LatticeSpec}) = "Cell lattice"
SI.plot_availability(::Type{LatticeSpec}, ::CellAdapter) = SI.available()
SI.plot_availability(::Type{LatticeSpec}, a::IntegratorAdapter) = a.integ isa CellSim ? SI.available() : SI.unavailable("needs a cell model")

mutable struct LatticeCanvas <: AbstractDomainCanvas
    const spec::LatticeSpec
    ax::Any
    cells::Any
    marks::Any
end
SI.make_canvas(spec::LatticeSpec, ::AbstractRunAdapter) = LatticeCanvas(spec, nothing, nothing, nothing)
SI.canvas_spec(::LatticeCanvas, plot::SI.PlotState) = LatticeSpec(; encoding = plot.encoding[].id)
SI.canvas_axes(c::LatticeCanvas) = c.ax === nothing ? Any[] : Any[c.ax]
SI.pick_hint(::LatticeCanvas) = "Click a cell to follow it"
SI.available_encodings(::LatticeCanvas, ::AbstractRunAdapter) =
    [EncodingSpec(:volume, "Cell volume"), EncodingSpec(:origin, "Founder or daughter"; categorical = true)]

# Colors, the values at both ends, and what the legend says.
const LOOKS = (;
    volume = (["#3b528b", "#21918c", "#fde725"], (1, 13), ["1 site", "7 sites", "13 sites or more"]),
    origin = (["#0072b2", "#e69f00"], (0, 1), ["founder", "daughter"]),
)
SI.legend_items(::LatticeCanvas, plot::SI.PlotState) = ((colors, _, names) = LOOKS[plot.encoding[].id]; [(c, n, "") for (c, n) in zip(colors, names)])

lattice(plot) = SI.state_at(plot.session.adapter, SI.current_frame(plot))
function cell_values(plot)
    u = lattice(plot)
    value(c) = plot.encoding[].id === :origin ? !(c in FOUNDERS) : count(==(c), u)
    values = Dict(c => c == 0 ? NaN32 : Float32(value(c)) for c in unique(u))
    return [values[c] for c in u]
end
function marked_sites(plot)
    s, st = plot.selection[], plot.session
    r = s isa CellSelection && s.item === st.active_item[] ? SI.resolve(s, st.adapter, plot.cursor[]) : nothing
    return r === nothing || r.status === :absent ? Makie.Point2f[] : Makie.Point2f.(Tuple.(findall(==(r.selection.cell), lattice(plot))))
end
function draw!(c::LatticeCanvas, plot)
    colors, range, _ = LOOKS[plot.encoding[].id]
    Makie.update!(c.cells; arg3 = cell_values(plot), colormap = Makie.to_colormap(colors), colorrange = range)
    Makie.update!(c.marks; arg1 = marked_sites(plot))
    c.ax.title[] = join(filter(!isempty, ["Cells", SI.outside_note(plot)]), " · ")
    return nothing
end
SI.apply_encoding!(c::LatticeCanvas, plot::SI.PlotState, ::EncodingSpec) = draw!(c, plot)

function SI.mount_canvas!(c::LatticeCanvas, slot, plot::SI.PlotState)
    st, u = plot.session, lattice(plot)
    plot.encoding[] = SI.find_encoding(plot, c.spec.encoding)
    c.ax = Makie.Axis(slot; aspect = Makie.DataAspect(), xlabel = "i", ylabel = "j")
    c.cells = Makie.heatmap!(c.ax, axes(u)..., cell_values(plot))
    c.marks = Makie.scatter!(c.ax, marked_sites(plot); color = SI.pick_color(st.theme[]), markersize = 7)
    SI.style_axis!(c.ax, st.theme[])
    draw!(c, plot)
    foreach(o -> SI.track!(plot, on(_ -> draw!(c, plot), o)), (plot.cursor, plot.selection, st.data_version))
    SI.track!(plot, on(enc -> SI.apply_encoding!(c, plot, enc), plot.encoding))
    SI.track!(plot, on(t -> (SI.style_axis!(c.ax, t); c.marks.color[] = SI.pick_color(t); nothing), st.theme))
    SI.wire_axis_clicks!(pos -> SI.handle_click!(plot, pos), c.ax, plot)
    return c
end
function SI.pick_at(::LatticeCanvas, plot::SI.PlotState, pos)
    c = get(lattice(plot), Tuple(round.(Int, pos)), 0)
    return c == 0 ? SI.NoSelection() : CellSelection(plot.session.active_item[], c)
end
function SI.export_plot(io::IO, ::LatticeSpec, ::AbstractRunAdapter)
    println(io, "ax = Axis(fig[1, 1]; aspect = DataAspect())")
    return println(io, "heatmap!(ax, [c == 0 ? NaN : count(==(c), sol.u[i_cursor]) for c in sol.u[i_cursor]])")
end

# --- 4. steering ---------------------------------------------------------------------------------------

struct RemoveCellTool <: SI.AbstractClickTool end
struct CellRemoved <: SI.AbstractProvenanceEvent    # without `export_event`: exports start after it
    t::Float64
    cell::Int
end
SI.event_label(e::CellRemoved) = "removed cell $(e.cell)"
SI.tool_label(::RemoveCellTool) = "Remove cell"
SI.available_tools(::LatticeCanvas, ::IntegratorAdapter) = [SI.InspectTool(), RemoveCellTool()]
function SI.apply_tool!(::RemoveCellTool, item::SI.AbstractItem, ::LatticeCanvas, click::SI.Click)
    a, s = SI.run_adapter(item), click.selection
    s isa CellSelection && s.cell in a.integ.u || return SI.ToolOutcome("Click a cell that is alive now"; applied = false)
    SI.edit_state!(a, replace(a.integ.u, s.cell => 0))
    return SI.ToolOutcome("Removed cell $(s.cell)", CellRemoved(a.integ.t, s.cell))
end

struct CellForkRule <: SI.AbstractForkRule end
SI.fork_rule_for_problem(::CellProblem) = CellForkRule()
SI.is_random(::CellProblem) = false
function SI.can_fork(rule::CellForkRule, a::AbstractRunAdapter, point::SI.ForkPoint)
    any(!iszero, point.u) || return SI.unavailable("no cells are left")
    return invoke(SI.can_fork, Tuple{SI.AbstractForkRule, AbstractRunAdapter, SI.ForkPoint}, rule, a, point)
end

end
