using Test
using SciMLInspector
using Bonito: Bonito, DOM
using CommonSolve: CommonSolve
using Observables: Observables, Observable
using OrdinaryDiffEqTsit5: Tsit5
const SI = SciMLInspector
using .TestModels

# A page without a browser, and one output in it that can be replaced.
page() = Bonito.Session(Bonito.NoConnection(); asset_server = Bonito.NoServer())
output(p) = Bonito.Session(p)
html(s, x) = string(Bonito.jsrender(s, x))
live(; kw...) = inspect(TestModels.lv_prob(), Tsit5(); kw...)
param(v, name = :a) = SI.current_parameter(v.controller, only(filter(d -> d.name === name, SI.inspectable_symbols(v.state.adapter))))

@testset "a view is part of the page it is put into" begin
    p = page()
    v = inspect(TestModels.lv_sol(); title = "inside")
    h = html(p, DOM.div("some text", v))
    @test occursin("some text", h) && count("class=\"si-root\"", h) == 1 && occursin("inside", h)
    @test !occursin("rel=\"icon\"", h)                       # the tab icon belongs to the page
    # WGLMakie numbers the scenes of a page; the second view must go on where the first one stopped
    @test Bonito.get_metadata(p, :wglmakie_scene_order) == 2
    # the same view again gets a figure and a state of its own
    h2 = html(p, v)
    @test count("class=\"si-root\"", h2) == 1 && Bonito.get_metadata(p, :wglmakie_scene_order) == 3
    @test occursin("rel=\"icon\"", string(v.render(page())))    # a page of its own
    close(p)
    @test isopen(v)                                           # a saved run can be shown again, or saved as a picture
    close(v)
end

@testset "the value of a KaimonSlate cell stays an iframe" begin
    v = task_local_storage(() -> inspect(TestModels.lv_sol()), :slate_ctx, (; notebook = "nb", docid = "d-embed", cell = () -> "c"))
    h = html(page(), v)
    @test v.cell !== nothing && occursin("<iframe", h) && !occursin("si-root", h)
    close(v)
end

@testset "an embedded live run ends with its place in the page" begin
    wait_for(f) = timedwait(f, 10; pollint = 0.02) === :ok
    p = page()
    v = live()
    s = output(p)
    html(s, v)
    @test v.controller.clients[] == 1
    close(s)
    @test !isopen(v) && v.controller.closed[] && wait_for(() -> istaskdone(v.controller.task))
    @test occursin("si-root", html(output(p), v))              # shown again: a new run

    # Bonito keeps the session of a replaced output until the next one is replaced
    v = live()
    s = output(p)
    html(s, v)
    SI.play!(v.controller)
    @test wait_for(() -> SI.frame_count(v.state.adapter) > 2)
    Bonito.detach_subsession!(s)
    @test wait_for(() -> !isopen(v)) && wait_for(() -> istaskdone(v.controller.task))
    @test v.controller.status[] === :paused

    # taken out of the page while its session lives on
    v = live()
    html(output(p), v)
    SI.play!(v.controller)
    v.controller.ack_tick[] = -1
    @test !v.controller.running[] && v.controller.status[] === :paused && isopen(v)
    close(v)

    # shown twice: the end of one place leaves the other alone
    v = live()
    s1, s2 = output(p), output(p)
    html(s1, v); html(s2, v)
    close(s2)
    @test isopen(v) && !v.controller.closed[]
    close(s1)
    @test !isopen(v)

    # a page of its own only pauses it, as before
    v = live()
    q = page()
    v.render(q)
    SI.play!(v.controller)
    close(q)
    @test isopen(v) && !v.controller.running[]
    close(v)
    close(p)
end

@testset "bind takes Observables and widgets" begin
    o = Observable(2.0)
    v = live(; bind = (; a = o))
    @test param(v) == 2.0                                     # applied at once
    o[] = 1.25
    @test param(v) == 1.25
    o[] = NaN                                                  # not a parameter value: ignored
    @test param(v) == 1.25
    SI.set_parameter!(v.controller, :a, 0.75)
    @test o[] == 0.75
    # every page steers with the same control
    q = v.build()
    o[] = 1.75
    @test param(v) == param(q) == 1.75
    SI.set_parameter!(q.controller, :a, 0.5)
    @test param(v) == 0.5 && o[] == 0.5
    n = length(SI.provenance(SI.active_item(v.state)).events)
    o[] = 0.5                                                  # no change, no edit
    @test length(SI.provenance(SI.active_item(v.state)).events) == n
    close(q.controller); close(v)
    @test isempty(Observables.listeners(o))

    for bind in (:a => o, [:a => o], ["a" => o], Dict(:a => o))
        v = live(; bind)
        @test only(SI.resolve_bindings(v.state.adapter, bind)).param === :a && param(v) == o[]
        close(v)
    end

    # an Observable of whole numbers does not take others
    k = Observable(3)
    v = live(; bind = [:b => k])
    b = only(SI.resolve_bindings(v.state.adapter, [:b => k]))
    SI.set_parameter!(v.controller, :b, 2.5)
    @test param(v, :b) == 2.5 && k[] == 3 && occursin("whole numbers", SI.bind_note(b, 2.5))
    SI.set_parameter!(v.controller, :b, 4.0)
    @test k[] === 4 && SI.bind_note(b, 4.0) == ""
    close(v)

    # a slider moves, and keeps to its values
    sl = Bonito.Slider(0.5:0.25:3.0; value = 1.5)
    v = live(; bind = (; a = sl))
    b = only(SI.resolve_bindings(v.state.adapter, (; a = sl)))
    @test b.control === :slider && b.domain == collect(0.5:0.25:3.0)
    SI.set_parameter!(v.controller, :a, 2.0)
    @test sl.value[] == 2.0 && sl.index[] == 7
    SI.set_parameter!(v.controller, :a, 2.1)
    @test param(v) == 2.1 && sl.value[] == 2.0 && sl.index[] == 7
    sl.index[] = 1
    @test param(v) == 0.5
    close(v)
    ni = Bonito.NumberInput(1.0)
    v = live(; bind = (; a = ni))
    SI.set_parameter!(v.controller, :a, 2.1)
    @test ni.value[] == 2.1
    close(v)

    @test_throws "`zzz` is not a tunable parameter" live(; bind = (; zzz = o))
    @test_throws "must hold a finite number" live(; bind = (; a = Observable("x")))
    @test_throws "must hold a finite number" live(; bind = (; a = Observable(true)))
    @test_throws "a widget or an Observable" live(; bind = (; a = 1.5))
end

@testset "the theme of a book" begin
    function theme_in(book; kw...)
        p = page()
        book === nothing || Bonito.set_metadata!(p, :current_book, book)
        v = inspect(TestModels.lv_sol(); kw...)
        html(output(p), v)
        name = v.state.theme[].name
        close(v); close(p)
        return name
    end
    pref(x) = (; theme_preference = Observable(x))
    @test theme_in(pref("light")) === :light
    @test theme_in(pref("dark")) === :dark
    @test theme_in(pref("light"); theme = :dark) === :dark     # what the code asks for wins
    @test theme_in((; other = 1)) === :dark                    # a book of another version is no error
    @test theme_in(nothing) === :dark                          # not a book
end
