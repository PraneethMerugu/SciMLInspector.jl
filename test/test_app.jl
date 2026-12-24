using Test
using SciMLInspector
using Bonito: Bonito
using OrdinaryDiffEqTsit5: Tsit5
const SI = SciMLInspector
using .TestModels

@testset "views for every built-in target" begin
    cases = [
        (TestModels.lv_sol(), PhaseSpec),
        (TestModels.lorenz_sol(), PhaseSpec),
        (TestModels.heat1_sol(), KymographSpec),
        (TestModels.heat2_sol(), FieldSliceSpec),
        (TestModels.heat3_sol(), FieldSliceSpec),
        (TestModels.sde_sol(), PhaseSpec),
    ]
    for (sol, S) in cases
        v = inspect(sol)
        @test v isa InspectorView
        @test [ps.kind for ps in v.state.plots] == [S, TimeseriesSpec] && v.state.layout === :main_strip
        @test v.app isa Bonito.App
        @test occursin("InspectorView(SolutionAdapter", repr(v))
        @test showable(MIME"text/html"(), v)
        close(v)
        @test !isopen(v)
    end
    s = inspect((; a = 1.0, b = 2.0))
    @test cv(s) isa SI.SummaryCanvas && length(s.state.plots) == 1
    ts = inspect(TestModels.lv_sol(); plots = [TimeseriesSpec()])
    @test cv(ts) isa SI.TimeseriesCanvas && length(ts.state.plots) == 1
    @test pl(ts).encoding[].id === :raw
    pp = inspect(TestModels.lorenz_sol(); plots = [PhaseSpec(; idxs = (:x, :z))])
    @test [d.name for d in cv(pp).projection] == [:x, :z]
    @test_throws ArgumentError inspect(TestModels.lv_sol(); plots = [TimeseriesSpec(; idxs = [:nope])])
    @test_throws ArgumentError inspect(TestModels.lv_sol(); plots = [PhaseSpec(; idxs = (:x, :nope))])
    @test [d.name for d in cv(inspect(TestModels.lv_sol(); plots = [TimeseriesSpec(; idxs = [:y])])).series[]] == [:y]
end

@testset "phase portrait 2D <-> 3D rebuild and pick" begin
    v = inspect(TestModels.lorenz_sol())
    c = cv(v)
    @test c.ax isa SI.Makie.Axis3
    two = only(filter(o -> length(o) == 2 && o[1].name === :x && o[2].name === :z, c.projection_options))
    for _ in 1:3
        SI.set_projection!(c, pl(v), two)
        @test c.ax isa SI.Makie.Axis
        SI.set_projection!(c, pl(v), c.projection_options[1])
        @test c.ax isa SI.Makie.Axis3
    end
    lv = inspect(TestModels.lv_sol())
    xs, ys = lv.state.adapter.sol[:x], lv.state.adapter.sol[:y]
    pk = SI.pick_at(cv(lv), pl(lv), [xs[9], ys[9]])
    @test pk == SI.StatePoint(:A, lv.state.adapter.sol.t[9])
    SI.handle_click!(pl(lv), [xs[9], ys[9]])
    @test lv.state.selection[] == pk && SI.current_frame(lv.state) == 9
    @test startswith(lv.state.selection_text[], "A · t = ") && occursin("x = $(SI._fmt(xs[9]))", lv.state.selection_text[])
    @test cv(lv).vf_box[].data.valid    # 2-state ODE: vector field + nullclines available
end

@testset "field canvas modes, slices, ranges, picks" begin
    v = inspect(TestModels.heat3_sol())
    c = cv(v)
    @test c.mode === :slice
    SI.set_slice!(c, pl(v), 1, 2)
    @test size(c.box[].data.values) == (9, 10)
    SI.set_slice!(c, pl(v), 2, 4)
    @test size(c.box[].data.values) == (8, 10)
    @test SI._range_mode(c, v.state.adapter) === :global         # a saved run: the whole run
    for m in (:frame, :fixed_t0, :global)
        SI.set_range_mode!(c, pl(v), m)
        @test c.range_mode === m
    end
    pk = SI.pick_at(c, pl(v), [3.0, 5.0])
    @test pk == SI.SiteSelection(:A, (3, 4, 5))
    k = inspect(TestModels.heat1_sol())
    @test cv(k).mode === :kymograph
    pk1 = SI.pick_at(cv(k), pl(k), [1.0, 30.0])
    @test pk1 == SI.SiteSelection(:A, (30,))
    # time is an axis of the kymograph: a click there also moves the clock to that time
    ts = k.state.adapter.sol.t
    SI.handle_click!(pl(k), [ts[4], 30.0])
    @test SI.current_frame(k.state) == 4
    @test occursin("u = $(SI._fmt(k.state.adapter.sol.u[4][30]))", k.state.selection_text[])
end

@testset "field colors: the whole run for saved runs, centered on zero on request" begin
    v = inspect(TestModels.heat2_sol())
    c, ps = cv(v), pl(v)
    lims() = c.box[].data.colorrange
    all_ = extrema(Float32, Iterators.flatten(v.state.adapter.sol.u))
    @test lims() == all_
    SI.go_to_frame!(v.state, SI.frame_count(v.state.adapter))      # the field has decayed, its colors say so
    @test lims() == all_ && maximum(c.box[].data.values) < all_[2]
    @test SI.plot_spec(ps) == FieldSliceSpec()
    SI.set_range_mode!(c, ps, :frame)
    @test lims() == extrema(c.box[].data.values) && SI.plot_spec(ps) == FieldSliceSpec(; range = :frame)
    SI.set_diverging!(c, ps, true)
    m = maximum(abs, c.box[].data.values)
    @test lims() == (-m, m) && c.cb_colormap[] === :balance && SI.plot_spec(ps).diverging
    SI.set_encoding!(ps, :gradient)
    @test c.cb_colormap[] === :viridis && lims()[1] >= 0
    SI.set_diverging!(c, ps, false)
    SI.set_encoding!(ps, :delta_t0)                               # a difference always has its middle at zero
    @test lims()[1] == -lims()[2] && c.cb_colormap[] === :balance
    close(v)
    l = inspect(TestModels.heat2_prob(), Tsit5())
    @test SI._range_mode(cv(l), l.state.adapter) === :frame && SI.plot_spec(pl(l)) == FieldSliceSpec()
    close(l)
    k = inspect(TestModels.heat1_sol(); plots = [KymographSpec(; diverging = true)])
    @test cv(k).cb_colormap[] === :balance && SI.plot_spec(pl(k)) == KymographSpec(; diverging = true)
    close(k)
end

@testset "host notebook context (zero-dependency slate_ctx hook)" begin
    cleanups = Any[]
    progress = Tuple{String, Float64}[]
    ctx = (; theme = :light, width = 900, cleanup = f -> push!(cleanups, f), progress = (m, f) -> push!(progress, (m, f)))
    v = task_local_storage(:slate_ctx, ctx) do
        SI.emit_progress("half", 0.5)
        inspect(TestModels.lv_sol())
    end
    @test v isa InspectorView && v.cell !== nothing
    @test length(cleanups) == 1
    @test progress == [("half", 0.5)]
    @test SI.in_slate_cell() == false
    task_local_storage(:slate_ctx, Dict(:theme => "light")) do
        @test SI.host_theme(nothing) == "light"
        @test SI.host_theme(:dark) === :dark      # an explicit request wins over the host
    end
    @test SI.host_theme(nothing) === :dark
    foreach(f -> f(), cleanups)
    @test !isopen(v)
end

@testset "frame scrubbing updates status and expression readout" begin
    v = inspect(TestModels.lv_sol())
    SI.apply_expression!(v.state, "x + y")
    SI.go_to_frame!(v.state, 4)
    sol = v.state.adapter.sol
    @test occursin("frame 4/", v.state.status_text[])
    @test occursin(string(round(sol[:x][4] + sol[:y][4]; sigdigits = 4)), v.state.expr_status[])
    SI.apply_expression!(v.state, "x +")
    @test occursin("Parse error", v.state.expr_error[])
    @test v.state.compiled_expr !== nothing     # previous valid expression kept
    SI.apply_expression!(v.state, "")
    @test v.state.compiled_expr === nothing && v.state.expr_status[] == ""
end

@testset "readable one-line errors" begin
    e1 = try log(-1.95) catch e; e end
    s1 = SI.short_error(e1)
    @test !occursin('\n', s1) && occursin("negative real argument", s1) && !endswith(s1, ":")
    e2 = try Meta.parse("y > 1e400"; raise = true) catch e; e end
    @test SI.short_error(e2) == "Parse error: overflow in floating point literal"
    @test SI.short_error(ArgumentError("no item `Z`")) == "no item `Z`"
    @test length(SI.short_error(ErrorException(repeat("x", 1000)))) == 240
end

@testset "rejected expressions never leave a stale result" begin
    v = inspect(TestModels.lv_sol())
    st = v.state
    @test SI.apply_expression!(st, "x * y") !== nothing
    @test startswith(st.expr_status[], "x * y = ")
    # parse error: the old expression stays in use, and the readout says so
    @test SI.apply_expression!(st, "x +") === nothing
    @test st.compiled_expr.source == "x * y"
    @test startswith(st.expr_status[], "Still using x * y = ")
    @test startswith(st.expr_error[], "Parse error")
    SI.go_to_frame!(st, 5)                                # moving the cursor keeps both facts
    @test startswith(st.expr_status[], "Still using x * y = ")
    @test startswith(st.expr_error[], "Parse error")
    @test occursin("overflow", (SI.apply_expression!(st, "y > 1e400"); st.expr_error[]))
    # evaluation error: full message, no dangling colon, previous expression kept
    SI.apply_expression!(st, "log(x - 100)")
    @test occursin("negative real argument", st.expr_error[]) && !occursin(r":\s*$", st.expr_error[])
    @test st.compiled_expr.source == "x * y"
    # a valid Eval clears everything
    SI.apply_expression!(st, "x - y")
    @test st.expr_error[] == "" && startswith(st.expr_status[], "x - y = ")
    SI.apply_expression!(st, "")
    @test st.compiled_expr === nothing && st.expr_status[] == "" && st.expr_error[] == ""
    # with no previous expression a rejection shows no result at all
    @test SI.apply_expression!(st, "zz + 1") === nothing
    @test st.expr_status[] == "" && occursin("zz", st.expr_error[])
    close(v)
end

@testset "a selected field site follows the cursor" begin
    sol = TestModels.heat2_sol()
    v = inspect(sol)
    st, c = v.state, cv(v)
    SI.handle_click!(pl(v), [13.0, 12.0])
    @test st.selection[] == SI.SiteSelection(:A, (13, 12))
    @test occursin("t = 0.0", st.selection_text[]) && SI.current_frame(st) == 1
    for k in (6, length(sol.t))
        SI.go_to_frame!(st, k)
        @test occursin("t = $(SI._fmt(sol.t[k]))", st.selection_text[])
        @test occursin("u = $(SI._fmt(sol.u[k][13, 12]))", st.selection_text[])
    end
    close(v)
end

@testset "built-in themes: warning text is readable" begin
    for n in (:dark, :light)
        t = SI.InspectorTheme(n)
        @test SI.contrast_ratio(t.warn, t.surface) >= 4.5
        @test SI.contrast_ratio(t.warn, t.bg) >= 4.5
    end
end

@testset "non-finite fields are visible, not blank" begin
    v = inspect(TestModels.heat2_sol())
    st, c = v.state, cv(v)
    @test SI.apply_expression!(st, "u / (u - u)") !== nothing
    enc = only(filter(e -> e.id === :expr, SI.available_encodings(c, st.adapter)))
    SI.set_encoding!(pl(v), enc)
    @test occursin("no finite values", c.ax.title[])
    @test occursin("(no finite values)", c.cb_label[])
    SI.set_encoding!(pl(v), first(SI.available_encodings(c, st.adapter)))
    @test c.ax.title[] == "Field"
    close(v)
end

@testset "field aggregates are labelled with their expression names" begin
    v = inspect(TestModels.heat1_sol())
    labs = Dict(d.name => d.label for d in SI.inspectable_symbols(v.state.adapter) if d.kind === :derived)
    @test labs[:u_mean] == "u_mean" && labs[:u_norm] == "u_norm"
    @test SI.apply_expression!(v.state, labs[:u_mean] * " * 2") !== nothing
    close(v)
end

@testset "3-D projections explain that clicks inspect 2-D views" begin
    v = inspect(TestModels.lorenz_sol())
    c, st = cv(v), v.state
    @test length(c.projection) == 3
    @test st.selection_text[] == SI.PICK_HINT_3D
    two = first(filter(o -> length(o) == 2, c.projection_options))
    SI.set_projection!(c, pl(v), two)
    @test st.selection_text[] == SI.PICK_HINT
    close(v)
end

@testset "nullclines are labelled when drawn" begin
    v = inspect(TestModels.lv_sol())
    @test cv(v).vf_box[].data.valid
    @test cv(v).ax.subtitle[] == "dashed: nullclines dx/dt = 0 and dy/dt = 0"
    close(v)
    v3 = inspect(TestModels.lorenz_sol())
    two = first(filter(o -> length(o) == 2, cv(v3).projection_options))
    SI.set_projection!(cv(v3), pl(v3), two)
    cv(v3).vf_box[].data.valid || @test cv(v3).ax.subtitle[] == ""
    close(v3)
end
