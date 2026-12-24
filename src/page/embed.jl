# A view inside a Bonito page of someone else: `DOM.div(view)` in an app, or a BonitoBook cell.

"""
    Bonito.jsrender(session, view::InspectorView)

Put the view into the page of `session`. Without this method Bonito falls back to `show`, which starts a second
root session in the page; WGLMakie numbers its scenes from 1 again and nothing is drawn. The value of a
KaimonSlate cell stays an iframe with a page of its own.
"""
function Bonito.jsrender(session::Bonito.Session, v::InspectorView)
    v.cell === nothing || return HTML(sprint(show, MIME"text/html"(), v))
    return Bonito.jsrender(session, v.render(session; guest = v))
end

# --- theme of a BonitoBook ------------------------------------------------------------------

# The book of the page, or `nothing`. BonitoBook stores it in the session under this name. It is not a registered
# package, so it cannot be a weak dependency of a registered one and an extension is not possible; a missing
# entry or field here means the default theme and never an error.
host_book(session) = Bonito.get_metadata(session, :current_book)

# First guess, so that the view does not flash: what the browser prefers. The page has the last word.
function book_theme(book)
    pref = hasproperty(book, :theme_preference) ? book.theme_preference : nothing
    return pref isa Observables.AbstractObservable && pref[] == "light" ? _LIGHT : _DARK
end

"""
    follow_book_theme!(f, session, state, root)

Call `f(theme)` with the light or dark theme when the book around `root` is not like the view, now and whenever
the book switches. The page is asked for the color behind the view, not the book for its preference: a book can
force a theme in its `style.jl`, or switch with an attribute of the page, and its preference knows neither.
"""
function follow_book_theme!(f, session, st::SessionState, root)
    seen = Observable("")
    track!(
        st, on(seen) do name
            name in ("light", "dark") && st.theme[].name !== Symbol(name) && f(InspectorTheme(Symbol(name)))
            nothing
        end
    )
    Bonito.onload(
        session, root, js"""root => {
            const cv = document.createElement('canvas'); cv.width = cv.height = 1;
            const g = cv.getContext('2d', {willReadFrequently: true});
            const system = window.matchMedia('(prefers-color-scheme: dark)');
            let last = '';
            function look() {
                if (!root.isConnected) return;
                let name = 'light';
                for (let e = root.parentElement; e; e = e.parentElement) {
                    g.clearRect(0, 0, 1, 1);
                    g.fillStyle = getComputedStyle(e).backgroundColor;
                    g.fillRect(0, 0, 1, 1);
                    const [r, gr, b, a] = g.getImageData(0, 0, 1, 1).data;
                    if (a > 127) { name = 0.2126 * r + 0.7152 * gr + 0.0722 * b < 128 ? 'dark' : 'light'; break; }
                }
                if (name !== last) { last = name; $(seen).notify(name); }
            }
            system.addEventListener('change', look);
            const page = new MutationObserver(look);
            page.observe(document.documentElement, {attributes: true});
            // an output that was replaced must not keep listening
            const gone = setInterval(() => {
                if (root.isConnected) return;
                clearInterval(gone); page.disconnect(); system.removeEventListener('change', look);
            }, 10000);
            look();
        }"""
    )
    return nothing
end
