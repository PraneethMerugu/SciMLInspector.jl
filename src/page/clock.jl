# Time slider, playback and step buttons.

# One run: a slider over its frames. Several runs have different frames, so then it runs over time. An edited run comes
# and goes while the page is open, and the slider changes with it.
function playback_section(session, st::SessionState)
    frame_count(st.adapter) > 1 || return nothing
    several() = count(it -> it isa SolutionItem, st.items) > 1
    stops() = several() ? collect(0:TIMELINE_STOPS) : collect(1:frame_count(st.adapter))
    at() = several() ? _timeline_index(st) : current_frame(st)
    vals = stops()
    sl = _clock_slider(session, st, vals, map(_ -> several() ? "Time" : "Frame", session, st.items_version; ignore_equal_values = true), vals[at()])
    prev = btn("◀", "prev"; compact = true, title = "Previous frame")
    next = btn("▶", "next"; compact = true, title = "Next frame")
    track!(st, on(i -> (i == at() || (several() ? _go_to_stop!(st, i) : go_to_frame!(st, min(i, frame_count(st.adapter)))); nothing), sl.index))
    follow = function (_)
        new = stops()
        length(sl.values[]) == length(new) || (sl.values[] = new)
        i = at()
        sl.index[] == i || (sl.index[] = i)
        return nothing
    end
    foreach(o -> track!(st, on(follow, o)), (st.cursor, st.data_version))
    _step_buttons!(st, prev, next)
    return section("Playback", message(st.status_text; role = "frame-label"), row(prev, grow(sl), next; nowrap = true))
end

const PAGE_STEPS = 10     # frames per Page Up or Page Down

# The slider of the clock. A key moves by frames, as the step buttons do: the stops of a time slider lie closer
# together than the frames, so the browser's own steps would snap back to the frame they came from.
function _clock_slider(session, st::SessionState, stops, name, value)
    key = Observable("")
    track!(st, on(k -> _clock_key!(st, k), key))
    return slider(
        stops, "frame"; name, value, ariaValuetext = map(identity, session, st.status_text),
        onkeydown = js"""event => {
            if (['ArrowLeft', 'ArrowRight', 'ArrowUp', 'ArrowDown', 'PageUp', 'PageDown', 'Home', 'End'].includes(event.key) && !event.ctrlKey && !event.altKey && !event.metaKey) { event.preventDefault(); $(key).notify(event.key); }
        }""",
    )
end

function _clock_key!(st::SessionState, key::AbstractString)
    key in ("Home", "End") && return _go_to_end!(st, key == "End")
    n = key in ("ArrowRight", "ArrowUp") ? 1 : key in ("ArrowLeft", "ArrowDown") ? -1 : key == "PageUp" ? PAGE_STEPS : key == "PageDown" ? -PAGE_STEPS : 0
    step_cursor!(st, n)
    return nothing
end

# First or last recorded time; the far end of the steered run means its newest state.
function _go_to_end!(st::SessionState, last_::Bool)
    st.adapter isa IntegratorAdapter || !isempty(overlay_items(st)) || return go_to_frame!(st, last_ ? frame_count(st.adapter) : 1)
    lo, hi = _timeline(st)
    last_ && st.adapter isa IntegratorAdapter && last(run_times(st.adapter)) == hi && return follow_live!(st)
    go_to_time!(st, last_ ? hi : lo)
    return nothing
end

function _step_buttons!(st::SessionState, prev, next)
    track!(st, on(_ -> step_cursor!(st, -1), prev.value))
    track!(st, on(_ -> step_cursor!(st, 1), next.value))
    return nothing
end

const TIMELINE_STOPS = 1000

# First and last recorded time over the visible items: the range of the live time slider.
function _timeline(st::SessionState)
    ds = [time_domain(run_adapter(it)) for it in [active_item(st); overlay_items(st)]]
    return minimum(d -> min(d.t0, d.t1), ds), maximum(d -> max(d.t0, d.t1), ds)
end

function _timeline_index(st::SessionState)
    lo, hi = _timeline(st)
    t = something(cursor_time(st.cursor[]), hi)
    return hi > lo ? clamp(round(Int, (t - lo) / (hi - lo) * TIMELINE_STOPS), 0, TIMELINE_STOPS) + 1 : TIMELINE_STOPS + 1
end

function _go_to_stop!(st::SessionState, i::Integer)
    i == TIMELINE_STOPS + 1 && return _go_to_end!(st, true)
    lo, hi = _timeline(st)
    go_to_time!(st, lo + (hi - lo) * (i - 1) / TIMELINE_STOPS)
    return nothing
end

# The clock of a live view. The slider covers every visible one, so a time before a fork
# shows its parent; its range grows with live runs while its stops stay the same.
function _timeline_slider(session, st::SessionState)
    sl = _clock_slider(session, st, collect(0:TIMELINE_STOPS), "Time", _timeline_index(st) - 1)
    prev = btn("◀", "prev"; compact = true, title = "Previous frame")
    next = btn("▶", "next"; compact = true, title = "Next frame")
    track!(
        st, on(sl.index) do i
            i == _timeline_index(st) || _go_to_stop!(st, i)
            nothing
        end
    )
    sync = _ -> (i = _timeline_index(st); sl.index[] == i || (sl.index[] = i); nothing)
    foreach(o -> track!(st, on(sync, o)), (st.cursor, st.data_version))
    _step_buttons!(st, prev, next)
    return row(prev, grow(sl), next; nowrap = true)
end

function live_clock_section(session, st::SessionState)
    follow = btn("Follow live", "follow-live"; compact = true, title = "Show the newest state while the run advances")
    track!(st, on(_ -> follow_live!(st), follow.value))
    state = Observable(is_following(st))
    update = _ -> (f = is_following(st); state[] == f || (state[] = f); nothing)
    foreach(o -> track!(st, on(update, o)), (st.cursor, st.data_version))
    return section(
        "Time",
        _timeline_slider(session, st),
        row(
            follow, DOM.span(
                map(f -> f ? "following the run" : "stopped at the time in the header", session, state);
                class = "si-label", dataSiRole = "follow-state", dataOn = map(f -> f ? "1" : "0", session, state),
            )
        );
        role = "time",
    )
end

# The buttons also bring the clock back to the run: whoever presses them wants to see it advance. While it plays, the clock
# can still be moved away.
press_play!(ctrl::LiveController) = (ctrl.running[] || follow_live!(ctrl.state); toggle_play!(ctrl))
press_step!(ctrl::LiveController) = (pause!(ctrl); follow_live!(ctrl.state); CommonSolve.step!(ctrl))
