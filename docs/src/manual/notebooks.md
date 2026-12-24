# Notebooks

## KaimonSlate

`inspect(...)` as the last line of a cell shows the view in an iframe with a page of its own, served by Bonito. No Slate extension is needed for that. When the cell runs again, every open tab shows the new run in the arrangement you left.

- Put a slow solve in a cell of its own. A cell with a view always runs again, because its result must not be stored and shown later without the run behind it (the view declares its cell `volatile`).
- The browser must reach Bonito's server (`localhost`, port 9384 or the next free one). If the notebook runs on another machine, forward that port, or call `Bonito.configure_server!(; proxy_url)`. When the view does not answer, the cell says so.
- A view is closed when its cell runs again; `static_snapshot` of a closed view is an error.
- A PDF export contains a picture of each view, if the notebook is open in a browser. `static_snapshot(view)` in another cell gives a sharper one, with its own theme and size.
- A value written back with `set_bind` changes the control and the cells that read it. KaimonSlate 2.6.1 does not move the slider on a page that is already open; it shows the value after a reload.

- `SciMLInspectorSlateExt` (loaded with `SlateExtensionsBase`) registers KaimonSlate's UI palettes as inspector themes (`theme = :nord`, `:midnight`, `:daylight`, …). Palette colors that miss WCAG AA against the page, section, or widget background are blended toward the text color until they pass. Inside a Slate cell with no explicit theme, the default Slate palette is used. The theme toggle switches to the built-in theme of opposite lightness and back.
- Host controls: inside a Slate cell, `inspect(prob, alg)` binds each tunable parameter to a notebook `@bind` control of the same name (declare it with `hidden(…)` so the notebook does not draw a second slider). Moving the control steers the live run. To write slider changes back to the notebook, pass its `set_bind`: `inspect(prob, alg; set_bind = set_bind)`. Use `bind = [:α => :alpha]` for explicit pairs or `bind = nothing` to disable; naming a control the notebook does not have is an error. SlateExtensionsBase exposes no setter, so write-back needs that argument. A bound parameter's slider offers exactly the control's declared values, and write-back only sends values the control can take (in its own type, so integer sliders get integers); a typed value outside that domain still steers the run but leaves the control as is, with a note.

## BonitoBook

`inspect(...)` as the last line of a cell of a [BonitoBook](https://github.com/SimonDanisch/BonitoBook.jl) shows the view as part of the page. The same works in any Bonito app: `DOM.div("text", view)`, also with several views.

```julia
a = Components.Slider(1.0:0.1:3.0)                      # one cell
inspect(prob, Tsit5(); bind = ["p[1]" => a])            # another: the slider and the live run steer each other
map(x -> inspect(solve(remake(prob; p = [x, 1.0, 3.0, 1.0]), Tsit5())), a.value)   # solves again when the slider moves
```

- `bind = ["p[1]" => control]`, or `(; a = control)` for a parameter named `a`, takes a widget (Bonito's or the book's) or an Observable holding a number. Give the widget itself: with only `a.value` an edit in the inspector changes the value, but the thumb of the slider stays where it is. The rules are those of KaimonSlate controls: values the control does not have still steer the run, and the control keeps its value, with a note.
- Without `theme` the view is light or dark like the book and follows it when it switches.
- A live run ends when its cell runs again or the page closes. After a closed or reloaded page that takes until Bonito gives up on the connection (half a minute or so).
- The arrangement of plots is not kept when a cell runs again, and reloading the page starts the book over.

This is best effort, because BonitoBook is not a registered package. Checked by hand with commit `3b253b2` (0.2.0), Bonito 5.3.1 and WGLMakie 0.13.17 in headless Chrome, with its HTML export. Not checked: PDF and Markdown export, plugins such as slideshows, phones, notebooks on another machine, other browsers, a real GPU.
