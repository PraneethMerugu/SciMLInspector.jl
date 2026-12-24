# Two ways to show a view while precompiling, where no browser can run. Both call `f(drawn)` while the view
# is shown; `drawn()` does what WGLMakie does after a change: recompute the plots and send them.

const PAGE_TIMEOUT = 30.0      # seconds; a page that hangs must not stop the build

function _wait_until(done, what::AbstractString)
    t0 = time()
    while !done()
        time() - t0 < PAGE_TIMEOUT || error("timeout waiting for $what")
        sleep(0.005)
    end
    return nothing
end

# Render for a file, with Bonito's public interface only: no port and no websocket.
function _without_page(f, v::InspectorView)
    session = Bonito.Session(Bonito.NoConnection(); asset_server = Bonito.NoServer())
    try
        show(IOBuffer(), Bonito.session_dom(session, v.app))
        f(Bonito.post_notify_callback(v.figure))
    finally
        close(session)
    end
    return nothing
end

_with_children(s::Bonito.Session) = reduce(vcat, (_with_children(c) for c in values(s.children)); init = Any[s])

# Serve the view on a free loopback port and answer like the page's JavaScript, so that the code between Bonito
# and a browser is compiled too. It speaks Bonito's message protocol, which is internal and may change: any
# error here only means that `_without_page` is used.
function _with_page(f, v::InspectorView)
    HTTP, MsgPack = Bonito.HTTP, Bonito.MsgPack
    server = Bonito.Server(v.app, "127.0.0.1", 0)
    try
        HTTP.get("http://127.0.0.1:$(server.port)/"; retry = false, connect_timeout = 10)
        root = Bonito.root_session(v.app.session[])
        HTTP.WebSockets.open("ws://127.0.0.1:$(server.port)/$(root.id)") do ws
            received = Threads.Atomic{Int}(0)
            reader = @async try
                foreach(m -> Threads.atomic_add!(received, sizeof(m)), ws)
            catch       # the socket closed
            end
            tell(; msg...) = HTTP.WebSockets.send(ws, MsgPack.pack(Dict{String, Any}(String(k) => x for (k, x) in msg)))
            tell(; msg_type = Bonito.JSDoneLoading, exception = "nothing", session = root.id)
            _wait_until(() -> isready(root), "the page")
            untyped(value) = [
                (length(Observables.listeners(o)), key) for s in _with_children(root) for (key, x) in s.session_objects
                    for o in (hasproperty(x, :object) ? x.object : x,) if o isa Observable{Any} && o[] === value
            ]
            # the page of `own_page!` says how large its plots will be
            tell(; msg_type = Bonito.UpdateObservable, id = last(only(untyped((0, 0)))), payload = Any[900, 0])
            _wait_until(() -> !isempty(v.figure.scene.current_screens) && length(unique(last.(untyped(nothing)))) == 2, "the figure")
            # WGLMakie waits for the size of the canvas and then for the scene to be on screen. Both are untyped
            # observables without a value; the second has one more listener.
            (_, size_key), (_, done_key) = sort!(unique(untyped(nothing)))
            before = received[]
            tell(; msg_type = Bonito.UpdateObservable, id = size_key, payload = Any[900, 640])
            _wait_until(() -> received[] > before + 10_000, "the scene")
            tell(; msg_type = Bonito.UpdateObservable, id = done_key, payload = true)
            screen = only(v.figure.scene.current_screens)
            _wait_until(() -> isready(screen.plot_initialized), "the plots")
            f(Bonito.post_notify_callback(v.figure))
            close(ws)
            wait(reader)
        end
    finally
        close(server)
    end
    return nothing
end
