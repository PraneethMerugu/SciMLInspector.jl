# Steering of a live run.

function _example_watch(a::AbstractRunAdapter, st::SessionState)
    is_field(a) && return "u_max > 1"
    s = filter(d -> d.kind === :state, inspectable_symbols(a))
    isempty(s) && return "t > 1"
    v = _scalar_float(evaluate_symbol(a, s[1], current_frame(st)))
    thr = isfinite(v) ? round(abs(v) * 1.5 + 0.5; sigdigits = 2) : 1.0
    return "$(s[1].name) > $(thr)"
end

# What pressing Play does now; a failed run cannot go on either.
_play_label(ctrl::LiveController) = ctrl.status[] === :running ? "Pause" : integrator_finished(active_integ(ctrl)) ? "Restart" : "Play"

function live_section(session, st::SessionState, ctrl::LiveController)
    play = btn(_play_label(ctrl), "play"; title = "Play or pause. A finished run starts again with its current parameters.")
    track!(st, on(_ -> (s = _play_label(ctrl); play.content[] == s || (play.content[] = s); nothing), ctrl.status))
    stepb = btn("Step", "step"; title = "Advance by the stride")
    stride_in = numberinput(ctrl.stride[], "stride"; name = "Stride: steps per press")
    stride_err = Observable("")
    resetting = Ref(false)
    done_with!() = (ctrl.message[] = ""; ctrl.status[] === :error || (ctrl.last_error[] = ""); nothing)   # what an earlier action said
    track!(
        st, on(stride_in.value) do v
            resetting[] && return nothing
            if v isa Real && isfinite(v) && 1 <= v <= MAX_STRIDE && isinteger(v)
                ctrl.stride[] = Int(v)
                stride_err[] = ""
            else
                stride_err[] = "Stride must be a whole number from 1 to $(MAX_STRIDE) (got $(v))"
                resetting[] = true
                try
                    stride_in.value[] = Float64(ctrl.stride[])
                finally
                    resetting[] = false
                end
            end
            nothing
        end
    )
    watch_tf = textfield("", "watch"; name = "Watch: pause when this becomes true", placeholder = _example_watch(st.adapter, st))
    watch_btn = btn("Watch", "watch-set")
    track!(st, on(_ -> (set_watch!(ctrl, watch_tf.value[]); nothing), watch_btn.value))
    # Enter (the field's change event) sets the watch too
    track!(st, on(v -> (set_watch!(ctrl, v); nothing), watch_tf.value))
    ckb = btn("Checkpoint", "checkpoint")
    rwb = btn("Rewind", "rewind"; title = "Go back to the checkpoint, with its parameters")
    fkb = btn("Fork…", "fork-open"; title = "Continue this run as a new item, with other parameters")
    checkpoint_text = map(session, st.items_version, st.active_item; ignore_equal_values = true) do _, id
        pt = steered_item(ctrl).checkpoint
        "Checkpoint of $id: $(_is_start(pt) ? "its start, " : "")$(time_label(st.adapter)) = $(_fmt(pt.t)). Rewind goes back to it and drops what came after."
    end
    guarded(f) = _ -> begin
        try
            ctrl.status[] === :error || (ctrl.last_error[] = "")
            f()
        catch e
            e isa InterruptException && rethrow()
            ctrl.last_error[] = short_error(e)
        end
        nothing
    end
    track!(st, on(guarded(() -> (done_with!(); press_play!(ctrl))), play.value))
    track!(st, on(guarded(() -> (done_with!(); press_step!(ctrl))), stepb.value))
    track!(st, on(guarded(() -> checkpoint!(ctrl)), ckb.value))
    track!(st, on(guarded(() -> rewind!(ctrl)), rwb.value))
    fork_dom, open_fork! = fork_panel(session, st, ctrl)
    track!(st, on(guarded(open_fork!), fkb.value))
    return section(
        "Live steering",
        row(play, stepb, label("Stride"), grow(stride_in); nowrap = true),
        message(stride_err; kind = "error", role = "stride-error"),
        row(label("Watch"), grow(watch_tf), watch_btn; nowrap = true),
        message(ctrl.watch_status; kind = "warn", role = "watch-status"),
        message(ctrl.watch_error; kind = "error", role = "watch-error"),
        row(ckb, rwb, fkb),
        message(checkpoint_text; role = "checkpoint-text"),
        fork_dom,
        message(ctrl.message; kind = "ok", role = "live-message"),
        message(ctrl.last_error; kind = "error", role = "live-error");
        role = "live",
    )
end
