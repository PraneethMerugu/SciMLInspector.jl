# What callbacks keep themselves: data in closures and structs, and schedules in the storage of their task. A run needs both to go on
# as it would have.

# --- schedules that callbacks keep in their task ------------------------------------------

# What the code of a run keeps in the storage of the task it runs on. A `PeriodicCallback` keeps its schedule there, under a key
# that its copies share. Live runs are stepped by whatever task answers the page, and several runs share a task, so every run
# has its own and brings it along.
const RunStorage = IdDict{Any, Any}

# Call `f` with the entries of `store` in the task's storage. New entries and changes end up in `store`, not in the task.
function with_storage(f, store::RunStorage)
    task = task_local_storage()
    others = Pair{Any, Any}[k => v for (k, v) in task if haskey(store, k)]
    known = Base.IdSet{Any}(keys(task))
    merge!(task, store)
    return try
        f()
    finally
        for k in collect(keys(task))
            (haskey(store, k) || !(k in known)) && (store[k] = pop!(task, k))
        end
        foreach(((k, v),) -> task[k] = v, others)
    end
end

# Keys of the task's storage that a callback holds.
function _task_keys(c)
    f = _plain(c.affect!)
    return Symbol[getfield(f, i) for i in 1:nfields(f) if isdefined(f, i) && getfield(f, i) isa Symbol]
end
_has_schedule(c, storage::RunStorage) = any(k -> haskey(storage, k), _task_keys(c))

# That of an integrator made by the caller, who made it in this task.
function _storage_here(integ)
    here, store = task_local_storage(), RunStorage()
    for c in _all_callbacks_of(integ), k in _task_keys(c)
        haskey(here, k) && (store[k] = deepcopy(here[k]))
    end
    return store
end

# --- data of callbacks --------------------------------------------------------------------

# Callbacks of the run, without those that carry the jumps of a jump problem.
_all_callbacks(cb) = cb isa SciMLBase.CallbackSet ? Any[cb.continuous_callbacks..., cb.discrete_callbacks...] :
    cb === nothing ? Any[] : Any[cb]
function _all_callbacks_of(integ)
    own = _all_callbacks(_integ_option(integ, :callback))
    # `SSAStepper` keeps its jumps apart
    return hasproperty(integ, :cb) && hasproperty(integ.cb, :affect!) ? Any[own; integ.cb] : own
end
_plain_callback(c) = try
    Base.typename(typeof(c)).wrapper((_plain(getfield(c, i)) for i in 1:nfields(c))...)
catch e
    e isa InterruptException && rethrow()
    c
end
_own_callbacks(integ) = filter(c -> !_has_jumps(c) && !_only_saves(c), _all_callbacks_of(integ))

# Mutable things that hold no data of a model, or that cannot be copied.
const _NOT_DATA = Union{
    Module, Type, Method, Symbol, String, Regex, Ptr, Task, IO, Base.AbstractLock, AbstractChannel, Observables.AbstractObservable,
    Logging.AbstractLogger, Core.SimpleVector, Core.CodeInfo, Core.MethodInstance,
}
const _MAX_KEPT = 10^6

# The mutable objects a callback reaches through closures and plain structs: a `Ref`, an array, a boxed variable,
# a mutable struct. Global variables that its code names are not seen.
function _mutable_data!(out::Vector{Any}, @nospecialize(x), seen::Base.IdSet{Any} = Base.IdSet{Any}())
    x = _plain(x)
    T = typeof(x)
    (isbitstype(T) || x isa _NOT_DATA || _is_generated(x)) && return out
    if _is_cache(x)
        foreach(i -> isdefined(x, i) && getfield(x, i) isa Function && _mutable_data!(out, getfield(x, i), seen), 1:fieldcount(T))
    elseif ismutabletype(T)
        x in seen || (push!(seen, x); push!(out, x))
    else
        for i in 1:fieldcount(T)
            isdefined(x, i) && _mutable_data!(out, getfield(x, i), seen)
        end
    end
    return out
end
function _mutable_data(c)
    out, seen = Any[], Base.IdSet{Any}()
    for k in (:condition, :affect!, :affect_neg!, :initialize, :finalize)
        hasproperty(c, k) && _mutable_data!(out, getproperty(c, k), seen)
    end
    return out
end

_kept_copy(@nospecialize(x)) = x isa AbstractArray && length(x) > _MAX_KEPT ? nothing : try
    deepcopy(x)
catch e
    e isa InterruptException && rethrow()
    nothing
end
# Together, so that objects held twice stay one object.
_kept_copies(data::Vector{Any}) = any(x -> x isa AbstractArray && length(x) > _MAX_KEPT, data) ? Any[_kept_copy(x) for x in data] : try
    deepcopy(data)
catch e
    e isa InterruptException && rethrow()
    Any[_kept_copy(x) for x in data]
end

# Copies of the data of every callback, in the order of `_own_callbacks`; `nothing` for what cannot be copied.
_callback_memory(integ) = Vector{Any}[_kept_copies(_mutable_data(c)) for c in _own_callbacks(integ)]
_has_memory(integ) = any(c -> !isempty(_mutable_data(c)) || ismutabletype(typeof(_plain(c.affect!))), _own_callbacks(integ))

_same_memory(a::Vector{Vector{Any}}, b::Vector{Vector{Any}}) =
    length(a) == length(b) && all(((x, y),) -> length(x) == length(y) && all(_same_data(s, t) for (s, t) in zip(x, y)), zip(a, b))

# Equal contents, whatever the objects.
function _same_data(@nospecialize(x), @nospecialize(y), seen::Base.IdDict{Any, Any} = Base.IdDict{Any, Any}())
    x === y && return true
    typeof(x) === typeof(y) || return false
    x isa Union{String, Number} && return isequal(x, y)
    x isa _NOT_DATA && return true
    haskey(seen, x) && return true
    ismutabletype(typeof(x)) && (seen[x] = y)
    x isa AbstractDict && return length(x) == length(y) && all(k -> haskey(y, k) && _same_data(x[k], y[k], seen), keys(x))
    x isa AbstractSet && return issetequal(x, y)
    x isa DenseArray || return all(1:nfields(x)) do i
        isdefined(x, i) == isdefined(y, i) && (!isdefined(x, i) || _same_data(getfield(x, i), getfield(y, i), seen))
    end
    axes(x) == axes(y) || return false
    isbitstype(eltype(x)) && return isequal(x, y)
    return all(i -> isassigned(x, i) == isassigned(y, i) && (!isassigned(x, i) || _same_data(x[i], y[i], seen)), eachindex(x))
end

# Give `x` the contents of `kept`. The objects stay, because the model may read the same ones. `seen` maps the kept
# objects to those that got their contents, so two that were one object become one again, and one does not stand for two.
function _put_back!(@nospecialize(x), @nospecialize(kept), seen::Base.IdDict{Any, Any} = Base.IdDict{Any, Any}())
    haskey(seen, kept) && return seen[kept]
    seen[kept] = x
    if x isa AbstractDict
        old = copy(x)
        empty!(x)
        for (k, v) in kept
            x[deepcopy(k)] = haskey(old, k) ? _merged(old[k], v, seen) : deepcopy(v)
        end
        return x
    elseif x isa AbstractSet
        return union!(empty!(x), deepcopy(kept))
    elseif x isa DenseArray
        x isa Vector && resize!(x, length(kept))
        for i in eachindex(kept)
            isassigned(kept, i) || continue
            x[i] = isassigned(x, i) ? _merged(x[i], kept[i], seen) : deepcopy(kept[i])
        end
        return x
    end
    for i in 1:nfields(kept)
        isdefined(kept, i) || continue
        new = isdefined(x, i) ? _merged(getfield(x, i), getfield(kept, i), seen) : deepcopy(getfield(kept, i))
        isconst(typeof(x), i) || setfield!(x, i, new)
    end
    return x
end
function _merged(@nospecialize(old), @nospecialize(kept), seen)
    old isa _NOT_DATA && return kept isa _NOT_DATA ? kept : deepcopy(kept)
    haskey(seen, kept) && return seen[kept]
    fits = typeof(old) === typeof(kept) && ismutabletype(typeof(old)) && (!(old isa DenseArray) || old isa Vector || size(old) == size(kept)) &&
        !any(x -> x === old, values(seen))
    fits && return _put_back!(old, kept, seen)
    new = deepcopy(kept)
    ismutabletype(typeof(kept)) && (seen[kept] = new)
    return new
end

"""
    _continue_callbacks!(integ, point, storage; moved = true) -> (; doubts, stops)

Make a new or restarted integrator go on from a [`ForkPoint`](@ref): its last event, the data and the schedules of its
callbacks, and the stops they asked for (`stops`: those the integrator did not have). `storage` is that of the new run. `doubts`
says what could not be carried over. A callback with an `initialize` of the user has set itself up for the new start by now, and
its older data would not fit that any more. `moved` is `false` for a point at the start of the problem, where that is right.
"""
function _continue_callbacks!(integ, point, storage::RunStorage; moved::Bool = true)
    (; event, memory) = point
    _set_event!(integ, event)
    stops = setdiff(point.stops, _later_stops(integ))
    foreach(t -> solver_call(SciMLBase.add_tstop!, integ, oftype(integ.t, t)), stops)
    merge!(storage, deepcopy(point.storage))
    again = moved && any(_starts_anew, _own_callbacks(integ))
    lost = false
    for (c, kept) in zip(_own_callbacks(integ), memory)
        data = _mutable_data(c)
        if any(isnothing, kept) || length(data) != length(kept)
            lost = true
        elseif !all(((x, k),) -> _same_data(x, k), zip(data, kept))
            if _is_known(_plain(c.initialize))
                seen = Base.IdDict{Any, Any}()
                foreach((x, k) -> _put_back!(x, k, seen), data, kept)
            else
                again |= moved
            end
        end
    end
    at = "at t = $(_fmt(integ.t))"
    doubts = String[
        s for (is, s) in (
                again => "a callback set itself up again $at, so what it does later (such as the times of a periodic one) can differ from the unbroken run",
                lost => "a callback keeps data that could not be carried over $at",
                (moved && !_tells_events(integ)) => _untold_event(integ.t),
            ) if is
    ]
    return (; doubts, stops)
end
_starts_anew(c) = !_is_known(_plain(c.initialize)) && isempty(_mutable_data(c))

# `initialize` of a callback can change the state or the parameters, for example by a dose at the first time. At a point that
# was recorded after that, both are already right. Returns whether there was something to undo.
function _hold_start!(integ, u, p)
    same = isequal(integ.u, u)
    if !same
        if integ.u isa AbstractArray && ismutable(integ.u) && size(integ.u) == size(u)
            copyto!(integ.u, u)
        else
            integ.u = _copy_state(u)
        end
    end
    _same_p(integ.p, p) || (same = false; _restore_p!(integ, p))
    same || solver_call(SciMLBase.derivative_discontinuity!, integ, true)
    return !same
end
