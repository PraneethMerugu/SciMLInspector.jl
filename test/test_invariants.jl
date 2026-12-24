# Unit-level enforcement of the engineering invariants in DESIGN.md §6. The browser suite
# (test/browser) checks the same invariants end to end in headless Chromium.

using Test
using SciMLInspector
using Observables: Observable, on, off
using CommonSolve: CommonSolve
using OrdinaryDiffEqTsit5: Tsit5
using Bonito: Bonito
using Makie: Makie
const SI = SciMLInspector
using .TestModels

@testset "1. per-session state and Figure isolation" begin
    sol = TestModels.lv_sol()
    u_before = deepcopy(sol.u)
    v = inspect(sol)
    p1 = v.build()
    p2 = v.build()
    @test p1.state !== p2.state && p1.state !== v.state
    @test p1.figure !== p2.figure && p1.figure !== v.figure
    @test cv(p1) !== cv(p2)
    @test p1.state.cursor !== p2.state.cursor && p1.state.selection !== p2.state.selection
    SI.go_to_frame!(p1.state, 7)
    @test SI.current_frame(p1.state) == 7 && SI.current_frame(p2.state) == 1
    @test SI.current_frame(v.state) == 1
    SI.close_state!(p1.state)          # what a closing session does
    @test p1.state.closed[] && isempty(p1.state.observers)
    @test sol.u == u_before             # shared input data untouched
    SI.go_to_frame!(p2.state, 5)          # other sessions keep working
    @test cv(p2).box[].version >= 1
    p3 = v.build()                      # "reload" builds fresh, working parts
    @test SI.frame_count(p3.state.adapter) == length(sol.t)

    lv = inspect(TestModels.lv_prob(), Tsit5())
    q1 = lv.build()
    q2 = lv.build()
    i0 = SI.active_integ(lv.controller)
    i1 = SI.active_integ(q1.controller)
    i2 = SI.active_integ(q2.controller)
    @test i0 !== i1 && i1 !== i2
    CommonSolve.step!(q1.controller, 3)
    @test SI.frame_count(q1.state.adapter) == 4
    @test SI.frame_count(q2.state.adapter) == 1
    close(q1.controller)
    @test q1.controller.closed[] && !q2.controller.closed[]
    CommonSolve.step!(q2.controller)
    @test SI.frame_count(q2.state.adapter) == 2
    foreach(close, (q2.controller, lv))

    # a reloaded live page starts over without its forks, and names its first fork B again
    rv = inspect(TestModels.lv_prob(), Tsit5())
    for _ in 1:2
        q = rv.build()
        CommonSolve.step!(q.controller, 2)
        @test SI.item_id(SI.fork!(q.controller)) === :B
        close(q.controller)
        SI.close_state!(q.state)
    end
    close(rv)
end

@testset "2. concrete RenderFrameBox payloads" begin
    for T in (SI.PhaseCurve{SI.Makie.Point2f}, SI.PhaseCurve{SI.Makie.Point3f}, SI.PhaseMarks{SI.Makie.Point2f}, SI.VectorField, SI.FieldFrame, SI.SeriesFrame, SI.SummaryFrame)
        @test isconcretetype(SI.RenderFrameBox{T})
        @test all(isconcretetype, fieldtypes(T))
    end
    v = inspect(TestModels.lv_sol())
    @test cv(v).box isa Observable{SI.RenderFrameBox{SI.PhaseCurve}}
    @test cv(v, 2).box isa Observable{SI.RenderFrameBox{SI.SeriesFrame}}
    f = inspect(TestModels.heat2_sol())
    @test cv(f).box isa Observable{SI.RenderFrameBox{SI.FieldFrame}}
end

function check_encoding_order(v)
    st, c = v.state, cv(v)
    seen = Tuple{Symbol, Bool, Bool}[]   # (new id, new channel present, old channel present)
    prev = Ref(pl(v).encoding[])
    obs = on(pl(v).encoding; priority = 10_000) do enc
        push!(seen, (enc.id, !enc.computed || haskey(pl(v).channels, enc.id), !prev[].computed || haskey(pl(v).channels, prev[].id)))
        prev[] = enc
    end
    encs = filter(e -> e.id !== :expr, SI.available_encodings(c, st.adapter))
    order = vcat(encs, reverse(encs), encs)   # many consecutive switches in both directions
    for e in order
        e == pl(v).encoding[] && continue
        SI.set_encoding!(pl(v), e)
        @test pl(v).encoding[] == e
        for old in encs
            old.computed && old != e && @test !haskey(pl(v).channels, old.id)   # cleared after switching away
        end
    end
    off(obs)
    @test length(seen) >= 4
    @test all(s -> s[2], seen)   # switching TO a computed channel: populated before the flip
    @test all(s -> s[3], seen)   # switching AWAY: old channel still present during the flip
    return nothing
end

@testset "3. safe order of mutation in set_encoding!" begin
    check_encoding_order(inspect(TestModels.lv_sol()))
    check_encoding_order(inspect(TestModels.heat2_sol()))
    check_encoding_order(inspect(TestModels.heat1_sol()))
    # a computed channel that cannot be populated leaves the active encoding untouched
    v = inspect(TestModels.lv_sol())
    e_expr = only(filter(e -> e.id === :expr, SI.available_encodings(cv(v), v.state.adapter)))
    @test_throws SI.SafeExprError SI.set_encoding!(pl(v), e_expr)
    @test pl(v).encoding[].id === :auto
    SI.apply_expression!(v.state, "x * y")
    SI.set_encoding!(pl(v), e_expr)
    @test pl(v).encoding[].id === :expr
    @test pl(v).channels[:expr] ≈ v.state.adapter.sol[:x] .* v.state.adapter.sol[:y]
    # clearing the expression while it is displayed falls back to the default encoding
    # and drops the stale channel (found by the browser suite)
    SI.apply_expression!(v.state, "")
    @test pl(v).encoding[].id === :auto
    @test !haskey(pl(v).channels, :expr)
    vf = inspect(TestModels.heat2_sol())
    SI.apply_expression!(vf.state, "u > u_mean")
    SI.set_encoding!(pl(vf), only(filter(e -> e.id === :expr, SI.available_encodings(cv(vf), vf.state.adapter))))
    SI.apply_expression!(vf.state, "")
    @test pl(vf).encoding[].id === :value
    @test !haskey(pl(vf).channels, :expr)
    close(v); close(vf)
end

@testset "4. type-polymorphic Observable{Any} colorbar attributes" begin
    for v in (inspect(TestModels.lv_sol()), inspect(TestModels.heat2_sol()))
        c = cv(v)
        @test c.cb_ticks isa Observable{Any}
        @test c.cb_limits isa Observable{Any}
        @test c.cb_colormap isa Observable{Any}
        cat = only(filter(e -> e.categorical, SI.available_encodings(c, v.state.adapter)))
        num = first(SI.available_encodings(c, v.state.adapter))
        for _ in 1:2
            SI.set_encoding!(pl(v), cat)
            @test c.cb_ticks[] isa Tuple && c.cb_ticks[][2] isa Vector{String}
            SI.set_encoding!(pl(v), num)
            @test c.cb_ticks[] === Makie.automatic
            @test c.cb_limits[] isa Tuple{Float32, Float32}
        end
    end
end

@testset "5. integer-only render/ack ticks" begin
    v = inspect(TestModels.lv_prob(), Tsit5())
    ctrl = v.controller
    @test ctrl.render_tick isa Observable{Int}
    @test ctrl.ack_tick isa Observable{Int}
    t0 = ctrl.render_tick[]
    CommonSolve.step!(ctrl, 2)
    @test ctrl.render_tick[] == t0 + 1
    ctrl.ack_tick[] = ctrl.render_tick[]          # what the browser's rAF callback sends
    @test ctrl.acked[] == ctrl.render_tick[]
    close(v)
end

@testset "6. widget styling, contrast, overflow rules, favicon" begin
    for f in (SI.button_style, SI.dropdown_style, SI.input_style, SI.slider_style, SI.checkbox_style)
        @test f() isa Bonito.Styles
    end
    css = SI.inspector_css()
    @test occursin("overflow-x:clip", css)          # `hidden` would make the root a scroll container
    dd = sprint(show, MIME"text/plain"(), SI.dropdown_style())
    for rule in ("width", "max-width", "box-sizing", "text-overflow", "overflow")
        @test occursin(rule, dd)
    end
    @test occursin("white-space", sprint(show, MIME"text/plain"(), SI.button_style()))
    for th in (SI.InspectorTheme(:dark), SI.InspectorTheme(:light))
        for bg in (th.bg, th.surface, th.surface2), fg in (th.fg, th.muted, th.danger, th.warn, th.ok, th.accent)
            @test SI.contrast_ratio(fg, bg) >= 4.5
        end
        @test SI.contrast_ratio(th.plot_fg, th.plot_bg) >= 4.5
        @test occursin("--si-bg:$(th.bg)", css)
    end
    @test startswith(SI.favicon_data_uri(), "data:image/svg+xml,")
    @test !occursin('#', SI.favicon_data_uri())
    @test isfile(SI._FAVICON_PATH)
    # all Bonito widgets are created through the styled helpers in widgets.jl
    srcdir = joinpath(pkgdir(SciMLInspector), "src")
    pat = r"Bonito\.(Button|Dropdown|Slider|TextField|NumberInput|Checkbox)\("
    for (root, _, files) in walkdir(srcdir), f in files
        endswith(f, ".jl") || continue
        f == "widgets.jl" && continue
        @test !occursin(pat, read(joinpath(root, f), String))
    end
    @test SI.contrast_ratio("#ffffff", "#000000") ≈ 21.0
end

@testset "theme switch restyles the figure" begin
    v = inspect(TestModels.lv_sol(); theme = :dark)
    st = v.state
    st.theme[] = SI.InspectorTheme(:light)
    @test v.figure.scene.backgroundcolor[] == SI.makie_color(SI.InspectorTheme(:light).surface)
    @test cv(v).ax.backgroundcolor[] == SI.makie_color(SI.InspectorTheme(:light).plot_bg)
end

# Julia lets a later file give a constant another value without a word, for example a number of points per step.
@testset "every constant is defined once" begin
    names = String[]
    for (dir, _, files) in walkdir(joinpath(pkgdir(SciMLInspector), "src")), f in filter(endswith(".jl"), files)
        append!(names, m[1] for m in eachmatch(r"^const (\w+) ="m, read(joinpath(dir, f), String)))
    end
    @test length(names) > 50
    @test isempty([n for n in unique(names) if count(==(n), names) > 1])
end
