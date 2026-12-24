# SciMLInspectorSlateExt, host parameter binding, and CairoMakie static snapshots (Milestone 3).
using Test
using SciMLInspector
using SciMLBase: SciMLBase, solve
using OrdinaryDiffEqTsit5: Tsit5
using Observables: Observable
using SlateExtensionsBase: SlateExtensionsBase
using CairoMakie: CairoMakie
using Downloads: Downloads
using Random: Random
const SI = SciMLInspector
using .TestModels

@testset "extensions load" begin
    @test Base.get_extension(SciMLInspector, :SciMLInspectorSlateExt) !== nothing
    @test Base.get_extension(SciMLInspector, :SciMLInspectorCairoMakieExt) !== nothing
end

@testset "Slate palettes become WCAG-AA inspector themes" begin
    names = SI.available_themes()
    for n in (:midnight, :graphite, :nord, :dracula, Symbol("solarized-dark"), :daylight, Symbol("solarized-light"))
        @test n in names
        t = SI.InspectorTheme(n)
        @test SI.contrast_ratio(t.fg, t.bg) >= 4.5
        @test SI.contrast_ratio(t.muted, t.bg) >= 4.5
        @test SI.contrast_ratio(t.muted, t.surface) >= 4.5
        @test SI.contrast_ratio(t.muted, t.surface2) >= 4.5
        @test SI.contrast_ratio(t.fg, t.surface2) >= 4.5
        @test SI.contrast_ratio(t.danger, t.surface) >= 4.5
        @test SI.contrast_ratio(t.plot_fg, t.plot_bg) >= 4.5
        @test all(c -> SI.contrast_ratio(c, t.plot_bg) >= 3.0, t.series)
        @test SI.contrast_ratio(t.accent, t.bg) >= 4.5
    end
    # solarized-dark's `dim` misses AA as given; it is corrected, not passed through
    ext = Base.get_extension(SciMLInspector, :SciMLInspectorSlateExt)
    raw = ext.SLATE_PALETTES["solarized-dark"]
    @test SI.contrast_ratio(raw.dim, raw.bg) < 4.5
    @test SI.InspectorTheme(Symbol("solarized-dark")).muted != raw.dim
    @test_throws ArgumentError SI.register_theme!(SI.InspectorTheme(:dark, raw))
    @test_throws ArgumentError SI.InspectorTheme(:no_such_theme)

    nord = SI.InspectorTheme(:nord)
    @test SI.is_dark(nord)
    @test SI.other_theme(nord).name === :light
    @test SI.other_theme(SI.InspectorTheme(:light), nord).name === :nord
    @test !SI.is_dark(SI.InspectorTheme(:daylight))
    @test SI.other_theme(SI.InspectorTheme(:daylight)).name === :dark

    v = inspect(TestModels.lv_sol(); theme = :nord)
    @test v.state.theme[].name === :nord
    close(v)
end

@testset "host default theme inside a Slate cell" begin
    @test SI.host_theme(nothing) === :dark
    task_local_storage(:slate_ctx, (; notebook = "nb")) do
        @test SI.host_theme(nothing) === :midnight
        @test SI.host_theme(:light) === :light
    end
end

# A control of the simulated notebook, with what the host offers to read and follow it.
controls(cs) = (;
    bind_names = () -> collect(keys(cs)), bind_value = n -> cs[n][],
    on_bind = (n, f) -> (h = SI.Observables.on(f, cs[n]); () -> SI.Observables.off(h)),
)

@testset "host controls drive live parameters" begin
    alpha = Observable{Any}(2.0)
    cleanups = Any[]
    ctx = (;
        notebook = "nb",
        controls((; a = alpha, unrelated = Observable{Any}(1)))...,
        cleanup = f -> push!(cleanups, f),
    )
    v = inspect(TestModels.lv_prob(), Tsit5())
    binds = task_local_storage(:slate_ctx, ctx) do
        @test SI.host_bind_names() == [:a, :unrelated]
        SI.resolve_bindings(v.state.adapter, :auto)
    end
    @test length(binds) == 1
    @test binds[1].param === :a && binds[1].control === :a
    @test isempty(SI.resolve_bindings(v.state.adapter, nothing))
    @test isempty(SI.resolve_bindings(v.state.adapter, :auto))     # outside a cell
    @test_throws ArgumentError task_local_storage(() -> SI.resolve_bindings(v.state.adapter, Dict(:zzz => :a)), :slate_ctx, ctx)
    # a control the notebook does not have is an error, not a slider that does nothing
    e = try task_local_storage(() -> SI.resolve_bindings(v.state.adapter, [:a => :alhpa]), :slate_ctx, ctx) catch e; e end
    @test e isa ArgumentError && occursin("no control `alhpa`", e.msg)

    da = only(filter(d -> d.name === :a, SI.inspectable_symbols(v.state.adapter)))
    written = Tuple{Symbol, Float64}[]
    opts = (; binds, set_bind = (n, x) -> push!(written, (n, x)))
    SI.attach_bindings!((; controller = v.controller, state = v.state), opts)
    @test SI.current_parameter(v.controller, da) == 2.0          # control value applied on attach
    alpha[] = 1.25
    @test SI.current_parameter(v.controller, da) == 1.25
    alpha[] = "not a number"                                      # ignored, no throw
    @test SI.current_parameter(v.controller, da) == 1.25

    close(v)      # the sidebar side (badge, slider sync, write-back) is checked in the browser suite

    # inside a cell, inspect() resolves bindings itself and registers cleanup
    foreach(f -> f(), cleanups); empty!(cleanups)
    v = task_local_storage(:slate_ctx, ctx) do
        inspect(TestModels.lv_prob(), Tsit5())
    end
    s = static_snapshot(v; formats = (:png,))         # the cell value works directly
    @test length(s.png) > 5000
    mktempdir() do dir
        @test filesize(save_snapshot(joinpath(dir, "cell.png"), v)) > 5000
    end
    alpha[] = 0.75
    @test SI.current_parameter(v.controller, da) == 0.75
    foreach(f -> f(), cleanups)                       # the cell runs again or is deleted
    @test !isopen(v) && isempty(SI.Observables.listeners(alpha))
    @test_throws ArgumentError static_snapshot(v)
end

@testset "a view in a cell is a page of its own" begin
    cleanups, effects = Any[], Symbol[]
    ctx(id) = (; notebook = "nb", docid = "d-page", cell = () -> id, cleanup = f -> push!(cleanups, f), effect = k -> push!(effects, k))
    cell(f, id = "c1") = task_local_storage(f, :slate_ctx, ctx(id))
    rerun() = (fs = copy(cleanups); empty!(cleanups); foreach(f -> f(), fs))
    html(v) = sprint(show, MIME"text/html"(), v)
    src(v) = replace(only(match(r"src=\"([^\"]+)\"", html(v)).captures), "&amp;" => "&")
    page(url) = read(Downloads.download(url), String)
    sol = TestModels.lv_sol()
    v = cell(() -> inspect(sol; title = "a <b> & \"c\""))
    @test v isa InspectorView && effects == [:volatile]      # the host must not store and replay it
    h = html(v)
    @test occursin("<iframe", h) && occursin("title=\"a &lt;b&gt; &amp; &quot;c&quot;\"", h) && occursin("allow=\"clipboard-write\"", h)
    first_url = src(v)
    @test occursin("si-root", page(first_url)) && !occursin("earlier run", page(first_url))
    # the next run has the same address with another run id; the old one says that it is gone
    rerun()
    @test !isopen(v) && occursin("earlier run", page(first_url)) && !occursin("class=\"si-root", page(first_url))
    v = cell(() -> inspect(sol))
    @test src(v) != first_url && first(split(src(v), '?')) == first(split(first_url, '?'))
    @test occursin("earlier run", page(first_url)) && occursin("class=\"si-root", page(src(v)))
    # closing the old view late does not take the page from the new one
    old, v = v, cell(() -> inspect(sol), "c2")
    @test first(split(src(old), '?')) != first(split(src(v), '?'))      # another cell, another address
    rerun()
    a, b = cell(() -> inspect(sol)), cell(() -> inspect(sol))
    @test first(split(src(a), '?')) != first(split(src(b), '?'))        # two views in one cell
    rerun()
    # the user's random numbers are not touched
    Random.seed!(1); x = rand(); Random.seed!(1); cell(() -> inspect(sol)); @test rand() == x
    rerun()
    # outside a cell the view is shown as before
    w = inspect(sol)
    @test w.cell === nothing && !occursin("<iframe", html(w))
    close(w)
end

@testset "write-back respects the notebook control's domain" begin
    SEB = SlateExtensionsBase
    a_obs = Observable{Any}(1.5)
    n_obs = Observable{Any}(3)
    widgets = Dict(
        :a => SEB.Widget("slider", (; min = 0.5, max = 3.0, step = 0.05), 1.5),
        :b => SEB.Widget("slider", (; min = 1, max = 10, step = 1), 3),
    )
    ctx = (;
        notebook = "nb",
        controls((; a = a_obs, b = n_obs))...,
        bind_widget = name -> get(widgets, name, nothing),
    )
    v = inspect(TestModels.lv_prob(), Tsit5())
    binds = task_local_storage(() -> SI.resolve_bindings(v.state.adapter, :auto), :slate_ctx, ctx)
    ba = only(filter(b -> b.param === :a, binds))
    bb = only(filter(b -> b.param === :b, binds))
    @test length(ba.domain) == 51 && ba.domain[1] == 0.5 && ba.domain[end] == 3.0
    @test bb.domain == collect(1:10) && eltype(bb.domain) == Any && bb.domain[1] isa Int
    @test SI.bind_value_for(ba, 1.25) == 1.25
    @test SI.bind_value_for(ba, 4.725) === nothing
    @test SI.bind_value_for(ba, 1.23) === nothing
    @test SI.bind_value_for(bb, 4.0) === 4                       # integer control gets an Int
    @test occursin("0.5:0.05:3.0", SI.bind_note(ba, 4.725))
    @test SI.bind_note(ba, 2.0) == ""

    written = Tuple{Symbol, Any}[]
    host = Dict(:a => a_obs, :b => n_obs)
    opts = (; binds, set_bind = (n, x) -> (push!(written, (n, x)); host[n][] = x))
    SI.attach_bindings!((; controller = v.controller, state = v.state), opts)
    da = only(filter(d -> d.name === :a, SI.inspectable_symbols(v.state.adapter)))
    db = only(filter(d -> d.name === :b, SI.inspectable_symbols(v.state.adapter)))
    SI.set_parameter!(v.controller, da, 4.725)                    # outside the control
    @test SI.current_parameter(v.controller, da) == 4.725         # the model still takes it
    @test isempty(written) && a_obs[] == 1.5                       # the control is not corrupted
    SI.set_parameter!(v.controller, da, 2.5)
    @test written[end] == (:a, 2.5)
    SI.set_parameter!(v.controller, db, 7.0)
    @test written[end] == (:b, 7) && written[end][2] isa Int
    close(v)
end

@testset "static snapshots (CairoMakie)" begin
    v = inspect(TestModels.lv_sol())
    @test !showable(MIME"image/png"(), v)      # the live view is never replaced by an image
    s = static_snapshot(v)
    @test s isa SI.StaticSnapshot
    @test s.png[1:8] == UInt8[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]
    @test occursin("<svg", s.svg)
    @test showable(MIME"image/png"(), s) && showable(MIME"image/svg+xml"(), s)
    @test sprint(show, MIME"image/png"(), s) |> codeunits |> length == length(s.png)
    mktempdir() do dir
        p = save_snapshot(joinpath(dir, "v.png"), v)
        @test filesize(p) == length(static_snapshot(v; formats = (:png,)).png) || filesize(p) > 1000
        q = save_snapshot(joinpath(dir, "v.svg"), v)
        @test occursin("<svg", read(q, String))
        @test_throws ArgumentError save_snapshot(joinpath(dir, "v.jpg"), v)
    end
    @test_throws ArgumentError static_snapshot(v; formats = (:pdf,))
    close(v)
    for v in (inspect(TestModels.heat2_sol()), inspect(TestModels.lv_sweep_ens()), inspect(TestModels.lv_prob(), Tsit5()))
        s = static_snapshot(v; formats = (:png,))
        @test length(s.png) > 5000
        @test isempty(s.svg)
        close(v)
    end
end
