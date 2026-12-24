# A view in a notebook cell is a page of its own, shown in an iframe. Notebooks replace a cell's output when
# the cell runs again, but WGLMakie numbers the scenes of a page and only draws the next number: a new output
# in the same page starts at 1 again and is never drawn. With its own page every run starts afresh, and every
# tab of the notebook gets its own session.

# The page of one view of a cell. It keeps its address over the runs of the cell, so its height can be
# remembered; which run is asked for is part of the address.
mutable struct CellPage
    const route::String
    @atomic showing::Any          # (; run, render) of the open view, or `nothing`
end
const _CELL_PAGES = Dict{String, CellPage}()
const _CELL_PAGES_LOCK = ReentrantLock()

# What the cell's output needs to show one run.
struct CellView
    page::CellPage
    run::String
    url::String
    title::String
    background::String
    height::Int                   # first guess in px; the page reports its real height
end

"""
    open_cell_page(render, key; title, background, height, favicon) -> CellView

Serve `render(session)` for one run of a cell. `key` names the view of the cell (`nothing` when the host does
not say which cell runs). Bonito's default server is used, so its configuration for proxies applies.
"""
function open_cell_page(render, key; title::AbstractString, background::AbstractString, height::Integer, favicon = nothing)
    run = bytes2hex(rand(RandomDevice(), UInt8, 16))       # not guessable, and the user's random numbers stay as they are
    route = "/sciml-inspector/" * (key === nothing ? run : bytes2hex(sha256(repr(key)))[1:32])
    page = lock(() -> get!(() -> CellPage(route, nothing), _CELL_PAGES, route), _CELL_PAGES_LOCK)
    @atomic page.showing = (; run, render)
    app = Bonito.App(; title, favicon) do session, request
        now = @atomic page.showing
        current = now !== nothing && endswith(request.target, now.run)
        body = current ? now.render(session) :
            DOM.div("This view belongs to an earlier run of the cell. Run the cell again."; class = "si-gone")
        return DOM.div(
            DOM.style("html,body{margin:0;background:$background}.si-root{border-radius:0}.si-gone{padding:12px;color:#888;font:13px sans-serif}"),
            body, DOM.script(replace(CELL_PAGE_SCRIPT, "__RUN__" => run)),
        )
    end
    server = Bonito.get_server()
    Bonito.route!(server, route => app)
    # KaimonSlate stores the results of slow cells and shows them later without running the cell. A live view
    # must not come back that way: it would show a run that is gone.
    effect = _host_fn(:effect)
    effect === nothing || effect(:volatile)
    return CellView(page, run, string(Bonito.online_url(server, route), "?run=", run), String(title), String(background), Int(height))
end

# The cell runs again or is deleted. The address stays, so that a page that is still loading says so.
function Base.close(v::CellView)
    now = @atomic v.page.showing
    now !== nothing && now.run == v.run && @atomicreplace v.page.showing now => nothing
    return nothing
end

_escape_html(s::AbstractString) = replace(s, "&" => "&amp;", "<" => "&lt;", ">" => "&gt;", "\"" => "&quot;")

function Base.show(io::IO, ::MIME"text/html", v::CellView)
    id = "si-view-" * v.run
    style = "width:100%;height:$(v.height)px;border:0;border-radius:10px;display:block;background:$(v.background)"
    return print(
        io, """<iframe id="$id" data-si-role="cell-view" src="$(_escape_html(v.url))" title="$(_escape_html(v.title))" allow="clipboard-write" style="$style"></iframe>""",
        """<div data-si-role="cell-view-note" hidden style="padding:8px 0;font:13px sans-serif">The view at $(_escape_html(v.url)) did not answer. """,
        "Run the cell again. If the notebook runs on another machine, forward that port or call <code>Bonito.configure_server!(; proxy_url)</code>.</div>",
        "<script>", replace(CELL_VIEW_SCRIPT, "__RUN__" => v.run), "</script>",
    )
end

# In the notebook: keep the iframe as high as its content, and offer its latest picture to the host as
# `window.__slateSnapshot[cell]()` (a base64 PNG, '' when there is none). The host calls that synchronously,
# so the page sends its picture ahead of time.
const CELL_VIEW_SCRIPT = """
(function() {
  const run = "__RUN__", frame = document.getElementById("si-view-" + run);
  if (!frame) return;
  const cell = frame.closest('[id^="cell-"]'), note = frame.nextElementSibling;
  const store = "si-height:" + frame.src.split("?")[0];
  let png = "", answered = false;
  try { const h = Number(sessionStorage.getItem(store)); if (h > 0) frame.style.height = h + "px"; } catch (_) {}
  function hear(e) {
    if (!frame.isConnected) { window.removeEventListener("message", hear); return; }
    if (e.source !== frame.contentWindow || !e.data || e.data.siRun !== run) return;
    answered = true; note.hidden = true;
    if (e.data.height > 0) {
      frame.style.height = e.data.height + "px";
      try { sessionStorage.setItem(store, e.data.height); } catch (_) {}
    }
    if (typeof e.data.png === "string") png = e.data.png;
  }
  window.addEventListener("message", hear);
  frame.addEventListener("load", () => setTimeout(() => { if (!answered) note.hidden = false; }, 5000));
  if (cell) (window.__slateSnapshot = window.__slateSnapshot || {})[cell.id.slice(5)] = () => png;
})();
"""

# In the page of the view: report the height, and a new picture after something changed.
const CELL_PAGE_SCRIPT = """
(function() {
  const run = "__RUN__";
  document.documentElement.lang = 'en';
  const tell = m => window.parent !== window && window.parent.postMessage(Object.assign({siRun: run}, m), "*");
  // a canvas that has not painted (or lost its WebGL context) reads back as one colour
  function blank(cv) {
    const n = 64, c2 = document.createElement('canvas');
    c2.width = n; c2.height = n;
    const g = c2.getContext('2d');
    g.drawImage(cv, 0, 0, n, n);
    const d = g.getImageData(0, 0, n, n).data;
    for (let i = 4; i < d.length; i += 4) {
      if (d[i] !== d[0] || d[i + 1] !== d[1] || d[i + 2] !== d[2] || d[i + 3] !== d[3]) return false;
    }
    return true;
  }
  // the legends are page elements over the canvas: draw them into a copy of it
  function withLegends(root, cv) {
    const spans = root.querySelectorAll('.si-plot-legend .si-legend > span');
    if (!spans.length) return cv;
    const c2 = document.createElement('canvas');
    c2.width = cv.width; c2.height = cv.height;
    const g = c2.getContext('2d'), box = cv.getBoundingClientRect(), k = cv.width / box.width;
    g.drawImage(cv, 0, 0);
    g.scale(k, k); g.textBaseline = 'middle';
    spans.forEach(s => {
      const clip = s.closest('.si-plot-legend').getBoundingClientRect(), r = s.getBoundingClientRect();
      if (r.right > clip.right + 1 || r.bottom > clip.bottom + 1) return;
      const w = s.querySelector('.si-swatch'), wr = w.getBoundingClientRect(), css = getComputedStyle(s);
      g.fillStyle = getComputedStyle(w).backgroundColor;
      g.fillRect(wr.left - box.left, wr.top - box.top, wr.width, wr.height);
      g.fillStyle = css.color; g.font = css.fontSize + ' ' + css.fontFamily;
      g.fillText(s.textContent, wr.right - box.left + 5, r.top - box.top + r.height / 2);
    });
    return c2;
  }
  function picture(root) {
    const cv = root.querySelector('canvas');
    if (!cv || !cv.width || !cv.height) return '';
    try { return blank(cv) ? '' : withLegends(root, cv).toDataURL('image/png').split(',')[1] || ''; } catch (_) { return ''; }
  }
  function start() {
    const root = document.querySelector('.si-root, .si-gone');
    if (!root) { setTimeout(start, 50); return; }
    const size = () => tell({height: Math.ceil(root.getBoundingClientRect().height)});
    new ResizeObserver(size).observe(root); size();
    let sent = '', timer = 0, since = 0;
    // the scene is drawn a little after the page changed: look again until it has settled
    function take(more) {
      since = 0;
      const p = picture(root), changed = p !== '' && p !== sent;
      if (changed) { sent = p; tell({png: p}); }
      if (changed || more > 0) timer = setTimeout(() => take(changed ? 2 : more - 1), 700);
    }
    // 300 ms after the last change, but at least every 2 s while a run advances
    function later() {
      const now = Date.now();
      since = since || now;
      clearTimeout(timer);
      timer = setTimeout(() => take(2), Math.max(0, Math.min(300, since + 2000 - now)));
    }
    new MutationObserver(later).observe(root, {attributes: true, childList: true, characterData: true, subtree: true});
    for (const e of ['pointerup', 'wheel']) document.addEventListener(e, later, {passive: true});
    let first = 0;
    (function painted() { if (!sent && first++ < 240) { take(0); setTimeout(painted, 500); } })();
  }
  start();
})();
"""
