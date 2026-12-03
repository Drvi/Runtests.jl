# Worker processes.
#
# One worker is one Julia process on this machine, connected to the coordinator
# over a loopback TCP socket. The coordinator sends one request at a time and the
# worker answers each on its root task before reading the next, so nothing in the
# protocol is concurrent:
#
#     EVAL  expr::Expr                       -> RESULT nothing            | ERROR message::String
#     RUN   spec::ItemSpec                   -> RESULT result::ItemResult | ERROR message::String
#     END   (spec::ItemSpec, test_end::Expr) -> RESULT result::ItemResult | ERROR message::String
#     FINISH (index::Int32, attempt::Int8, collect::Bool)
#                                            -> RESULT (; producers, failed, seconds) | ERROR message::String
#     ACTIVATE (project::String, load_path::Vector{String})
#                                            -> RESULT nothing            | ERROR message::String
#
# RUN and END are separate because they are timed separately: a profile's
# `test_end` is the suite's code, not the item's. FINISH follows only an attempt that
# registered producers and failed: it runs them, under a limit of its own.
#
# Errors cross as strings, because an exception can hold a type that exists only on
# the worker. The only object that crosses is an item's result, and one that cannot
# be serialized becomes an ERROR that says so.
#
# Each message is
#
#     id::UInt64  kind::UInt8  len::UInt32  payload[len]  MSG_BOUNDARY
#
# assembled whole before any of it is written, so a payload that fails to serialize
# leaves nothing on the wire. The header is raw, so a payload that fails to
# deserialize is still reported against its request. The boundary is a check, not
# a resynchronization point: a missing one means the stream is corrupt, and the
# connection is dropped.
#
# Closing the connection is the shutdown request: a worker exits when it reads EOF,
# whether the coordinator closed the socket or died.

export Worker, remote_eval, remote_fetch, remote_run, remote_end, remote_finish, remote_activate,
       inspect!, terminate!, WorkerTerminatedException, RemoteException

const KIND_EVAL     = UInt8(1)
const KIND_RUN      = UInt8(2)
const KIND_RESULT   = UInt8(3)
const KIND_ERROR    = UInt8(4)
const KIND_END      = UInt8(5)
const KIND_FINISH   = UInt8(6)
const KIND_ACTIVATE = UInt8(7)

# Same value as Distributed's: 10 bytes, so hitting it inside a payload by chance
# is not a practical concern.
const MSG_BOUNDARY = UInt8[0x79, 0x8e, 0x8e, 0xf5, 0x6e, 0x9b, 0x2e, 0x97, 0xd5, 0x7d]
const HEADER_BYTES = sizeof(UInt64) + sizeof(UInt8) + sizeof(UInt32)

# The coordinator writes a cookie to the worker's stdin, and the worker serves only
# the connection that presents it. Not against attackers: a port scanner or an
# endpoint agent that connects first is closed, and the worker keeps waiting for
# the coordinator (`accept_coordinator`).
const COOKIE_BYTES = 32

# A healthy worker exits within milliseconds of the connection closing. On SIGTERM
# Julia prints every thread's backtrace, a hung worker's most useful last words, and
# runs its exit hooks, which write its coverage tracefile, so SIGTERM gets time before
# SIGKILL. A process that exits waits none of it, and the exit is slow: Julia 1.11
# takes 0.6s on an idle Linux machine, and up to 5s with four busy processes per CPU.
# A process that survives SIGKILL is stuck in the kernel.
const GRACEFUL_EXIT_SECONDS = 3
const TERM_GRACE_SECONDS    = 10
const KILL_WAIT_SECONDS     = 10

### Framing ################################################################

struct Frame
    id      :: UInt64
    kind    :: UInt8
    payload :: Any
    error   :: Any     # the exception, when the payload could not be deserialized here
end

# Cap retained per-connection scratch buffers so one huge payload does not pin memory.
const MAX_RETAINED_BUFFER = 1_048_576

# `serialize` in the latest world, so a method a test item defined for its own type
# is used. Reuses `buf` in place to avoid per-message buffer growth and copies.
function encode_message!(buf::IOBuffer, id::UInt64, kind::UInt8, payload)
    truncate(buf, 0)
    write(buf, id, kind, UInt32(0))
    Base.invokelatest(serialize, buf, payload)
    len = UInt32(position(buf) - HEADER_BYTES)
    seek(buf, HEADER_BYTES - sizeof(UInt32))
    write(buf, len)
    seekend(buf)
    write(buf, MSG_BOUNDARY)
    return buf
end

function encode_message(id::UInt64, kind::UInt8, payload, sizehint::Integer = 0)
    buf = IOBuffer(; sizehint = max(Int(sizehint), 64))
    encode_message!(buf, id, kind, payload)
    return take!(buf)
end

# The byte buffers one reader reuses between messages. A connection is read by
# exactly one task (`process_responses` on the coordinator, `serve_requests` on the
# worker), so they need no lock.
struct FrameReader
    header   :: Vector{UInt8}
    payload  :: Vector{UInt8}
    boundary :: Vector{UInt8}
end

FrameReader() = FrameReader(
    zeros(UInt8, HEADER_BYTES), UInt8[], zeros(UInt8, length(MSG_BOUNDARY))
)

# Picked apart in place: `read(io, T)` of a number allocates a `Ref` per field.
@inline function header_field(buf::Vector{UInt8}, ::Type{T}, offset::Int) where {T}
    return GC.@preserve buf unsafe_load(Ptr{T}(pointer(buf, offset + 1)))
end

# Reads one frame. Throws `EOFError` or `IOError` when the connection is gone and
# `ErrorException` when the stream is corrupt. `read!` insists on every byte, so a
# connection cut mid-message is an `EOFError`, never a short payload.
function read_message(io::IO, r::FrameReader = FrameReader())
    read!(io, r.header)
    id = header_field(r.header, UInt64, 0)
    kind = header_field(r.header, UInt8, 8)
    len = header_field(r.header, UInt32, 9)
    # `resize!` down keeps the capacity, so after the first few messages this is
    # the same memory every time (capped at `MAX_RETAINED_BUFFER` afterwards).
    resize!(r.payload, len)
    read!(io, r.payload)
    read!(io, r.boundary)
    r.boundary == MSG_BOUNDARY ||
        error("message boundary missing after message $id (kind $kind, $len bytes): the stream is corrupt")
    payload, err = nothing, nothing
    try
        payload = Base.invokelatest(deserialize, IOBuffer(r.payload))
    catch e
        err = e
    end
    if length(r.payload) > MAX_RETAINED_BUFFER
        empty!(r.payload)
        sizehint!(r.payload, 0)
    end
    return Frame(id, kind, payload, err)
end

### Coordinator side #######################################################

struct Future
    id    :: UInt64
    value :: Channel{Any}
end

Base.fetch(f::Future) = fetch(f.value)

mutable struct Worker
    const lock       :: ReentrantLock    # guards `futures`, and the `terminated` check made when registering one
    const write_lock :: ReentrantLock    # guards `write_buf` and serialized socket writes
    write_buf        :: IOBuffer         # reusable encode buffer for outgoing requests
    const pid        :: Int
    const process    :: Base.Process
    const socket     :: TCPSocket
    const output_done :: Base.Event      # notified when `redirect_worker_output` finishes
    messages         :: Task
    output           :: Task
    process_watch    :: Task
    const futures    :: Dict{UInt64,Future}
    @atomic next_id    :: UInt64
    @atomic terminated :: Bool
    @atomic closing    :: Bool           # the coordinator closed the connection and expects the worker to exit on its own
    # Why the process was ended: the `from` of the first `terminate!`, `:interrupt`
    # for `kill!`. `:connection_lost` and `:process_exit` mean it ended on its own.
    @atomic ended_by   :: Symbol
    # On Windows, the job object the worker and every process it starts belong to,
    # until `end_group!` ends it; `C_NULL` elsewhere, or where no job could be made.
    @atomic job        :: Ptr{Cvoid}
    const on_exit    :: Any              # called with the worker once its process has exited, or nothing
end

struct WorkerTerminatedException <: Exception
    worker::Worker
end

function Base.showerror(io::IO, e::WorkerTerminatedException)
    print(io, "worker ", e.worker.pid, " terminated")
    process_exited(e.worker.process) && print(io, ": ", exit_description(e.worker.process))
end

"""
    exit_description(process) -> String

How a process ended, as a report says it: `exited with code 7`, or `killed by
signal 9 (Killed)`.
"""
function exit_description(p::Base.Process)
    p.termsignal == 0 || return string("killed by signal ", p.termsignal, signal_name(p.termsignal))
    # A Windows status such as 0xC0000005 means something in hex and nothing in decimal.
    code = p.exitcode
    return string("exited with code ", 0 <= code <= 255 ? string(code) : string("0x", string(UInt32(code % UInt32); base = 16, pad = 8)))
end

function signal_name(sig::Integer)
    Sys.iswindows() && return ""
    name = ccall(:strsignal, Cstring, (Cint,), sig)
    name == C_NULL && return ""
    # macOS appends the number ("Killed: 9"), which the caller has already said.
    return string(" (", replace(unsafe_string(name), r":\s*\d+$" => ""), ")")
end

"""
    RemoteException

A request failed on the worker. `msg` is the error and backtrace as the worker
printed them.
"""
struct RemoteException <: Exception
    pid :: Int
    msg :: String
end

Base.showerror(io::IO, e::RemoteException) = print(io, "on worker ", e.pid, ": ", e.msg)

Base.show(io::IO, w::Worker) = print(io, "Worker(pid=", w.pid,
    w.terminated ? ", terminated, signal=$(w.process.termsignal)" : "", ")")

# Every live worker process, so that an interrupted or crashed coordinator does
# not leave Julia processes behind holding onto memory. Finalizers are not run
# reliably at exit; this is.
const LIVE_PROCESSES = Set{Base.Process}()
const LIVE_LOCK = ReentrantLock()

# Registered when the first worker is tracked: a process that never starts one has
# nothing to clean up.
const ensure_cleanup_hook = OncePerProcess{Nothing}() do
    atexit(kill_leftovers)
    nothing
end

function track!(proc::Base.Process)
    ensure_cleanup_hook()
    @lock LIVE_LOCK begin
        filter!(Base.process_running, LIVE_PROCESSES)
        push!(LIVE_PROCESSES, proc)
    end
    return proc
end

untrack!(proc::Base.Process) = @lock LIVE_LOCK (delete!(LIVE_PROCESSES, proc); nothing)

"""
    live_worker_pids() -> Vector{Int32}

The worker processes this process has started and not yet seen end, from the moment
each is spawned: one still connecting or shutting down is among them.
"""
function live_worker_pids()
    pids = Int32[]
    @lock LIVE_LOCK for proc in LIVE_PROCESSES
        process_running(proc) || continue
        # It can end between the check and the lookup, which then throws.
        pid = try
            getpid(proc)
        catch e
            is_interrupt(e) && rethrow()
            continue
        end
        push!(pids, pid)
    end
    return pids
end

function kill_leftovers()
    @lock LIVE_LOCK begin
        for proc in LIVE_PROCESSES
            try
                signal!(getpid(proc), proc, Base.SIGKILL)
            catch
            end
        end
        empty!(LIVE_PROCESSES)
    end
    return nothing
end

# `detach` gives the worker its own process group, so on Unix a signal to the group
# reaches the subprocesses a test item started as well as the worker itself. The
# pid is the one recorded at spawn: an exited process cannot be asked for it.
function signal!(pid::Integer, proc::Base.Process, sig::Integer)
    process_running(proc) || return nothing
    if Sys.iswindows()
        try
            kill(proc, sig)
        catch e
            # TerminateProcess on a process that is already exiting fails with
            # ERROR_ACCESS_DENIED, which libuv reports as EACCES rather than ESRCH.
            (e isa Base.IOError && e.code == Base.UV_EACCES) || rethrow()
        end
    else
        err = ccall(:uv_kill, Cint, (Cint, Cint), -Cint(pid), Cint(sig))
        # ESRCH: nothing left in the group. EPERM: the group is gone and the id has
        # no owner we may signal — which is what a worker that died of a signal
        # looks like from here. Both mean the job is already done.
        err == 0 || err == Base.UV_ESRCH || err == Base.UV_EPERM ||
            throw(Base._UVError("kill", err))
    end
    return nothing
end

# Whether `proc` exits within `seconds`, woken by its exit or by one timer at the end
# rather than by polling. A timer that fires every few milliseconds is what Julia 1.12,
# exiting on Ctrl-C from wherever its first thread was, can catch in the middle of its
# callback, holding a lock that every later callback of that timer then waits on
# forever, so that the exit hangs.
function wait_exit(proc::Base.Process, seconds::Real)
    process_exited(proc) && return true
    done = Base.Event()
    timer = Timer(_ -> notify(done), seconds)
    Threads.@spawn (wait(proc); notify(done))
    try
        wait(done)
    finally
        close(timer)
    end
    return process_exited(proc)
end

"""
    end_group!(w::Worker)

Put down what is left of the processes a worker started, once the worker itself has
exited: whatever its items started and did not wait for would otherwise outlive it,
and one that inherited its output pipe keeps that pipe from ever reaching EOF.

On Unix they are the worker's process group: SIGTERM, then SIGKILL after
`TERM_GRACE_SECONDS`. Called straight after the leader is reaped: a process group's
id is not reused while the group has a member, so the signal can only reach
processes of that group. A process that left the group, by starting a session of
its own, is out of reach. On Windows they are the worker's job object, ended and
closed once; a process cannot leave a job that does not allow it.
"""
function end_group!(w::Worker)
    Sys.iswindows() && return end_job!(@atomicswap w.job = C_NULL)
    pid = w.pid
    pid <= 0 && return nothing
    alive() = ccall(:uv_kill, Cint, (Cint, Cint), -Cint(pid), 0) == 0
    alive() || return nothing
    ccall(:uv_kill, Cint, (Cint, Cint), -Cint(pid), Base.SIGTERM)
    deadline = time() + TERM_GRACE_SECONDS
    while alive() && time() < deadline
        sleep(0.05)
    end
    alive() && ccall(:uv_kill, Cint, (Cint, Cint), -Cint(pid), Base.SIGKILL)
    return nothing
end

# JOBOBJECT_EXTENDED_LIMIT_INFORMATION, which `SetInformationJobObject` takes for its
# class 9: 144 bytes on 64-bit Windows, `LimitFlags` at offset 16.
struct JobBasicLimits
    per_process_user_time::Int64
    per_job_user_time::Int64
    limit_flags::UInt32
    minimum_working_set::Csize_t
    maximum_working_set::Csize_t
    active_process_limit::UInt32
    affinity::UInt
    priority_class::UInt32
    scheduling_class::UInt32
end

struct JobExtendedLimits
    basic::JobBasicLimits
    io::NTuple{6, UInt64}
    process_memory_limit::Csize_t
    job_memory_limit::Csize_t
    peak_process_memory::Csize_t
    peak_job_memory::Csize_t
end

const JOB_OBJECT_EXTENDED_LIMIT_INFORMATION = Cint(9)
const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = UInt32(0x2000)
const PROCESS_SET_QUOTA_AND_TERMINATE = UInt32(0x0100 | 0x0001)

"""
    worker_job(pid) -> Ptr{Cvoid}

A job object holding process `pid`, on Windows, or `C_NULL`. Windows has no process
groups; a process a job holds brings every process it starts into the job, unless
the job lets them break away, which this one does not. The job is set to end what
it holds when its last handle closes, so a coordinator that dies takes its workers
and their processes with it. Assigned straight after the worker is spawned, before
it has run anything that could start a process. Anything that fails leaves the
worker outside a job, as it would be without one.
"""
function worker_job end

# The Windows API is `stdcall`, which only 32-bit Windows tells apart from C's, and
# which LLVM refuses to compile for other processors: the calls exist on Windows only.
@static if Sys.iswindows()
    function worker_job(pid::Integer)
        pid > 0 || return C_NULL
        job = ccall((:CreateJobObjectW, "kernel32"), stdcall, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{UInt16}), C_NULL, C_NULL)
        job == C_NULL && return C_NULL
        limits = Ref(JobExtendedLimits(
            JobBasicLimits(0, 0, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE, 0, 0, 0, 0, 0, 0),
            ntuple(_ -> UInt64(0), 6), 0, 0, 0, 0
        ))
        ok = ccall((:SetInformationJobObject, "kernel32"), stdcall, Cint, (Ptr{Cvoid}, Cint, Ptr{JobExtendedLimits}, UInt32),
                   job, JOB_OBJECT_EXTENDED_LIMIT_INFORMATION, limits, sizeof(JobExtendedLimits)) != 0
        if ok
            h = ccall((:OpenProcess, "kernel32"), stdcall, Ptr{Cvoid}, (UInt32, Cint, UInt32),
                      PROCESS_SET_QUOTA_AND_TERMINATE, 0, pid)
            ok = h != C_NULL && ccall((:AssignProcessToJobObject, "kernel32"), stdcall, Cint, (Ptr{Cvoid}, Ptr{Cvoid}), job, h) != 0
            h == C_NULL || ccall((:CloseHandle, "kernel32"), stdcall, Cint, (Ptr{Cvoid},), h)
        end
        ok && return job
        ccall((:CloseHandle, "kernel32"), stdcall, Cint, (Ptr{Cvoid},), job)
        return C_NULL
    end

    # End every process the job holds, and close it. The caller owns `job` and passes
    # it here once.
    function end_job!(job::Ptr{Cvoid})
        job == C_NULL && return nothing
        ccall((:TerminateJobObject, "kernel32"), stdcall, Cint, (Ptr{Cvoid}, UInt32), job, 1)
        ccall((:CloseHandle, "kernel32"), stdcall, Cint, (Ptr{Cvoid},), job)
        return nothing
    end
else
    worker_job(::Integer) = C_NULL
    end_job!(::Ptr{Cvoid}) = nothing
end

### Interrupts #############################################################

# Julia throws Ctrl-C into whichever task its first thread is running, or last ran.
# Without an interactive thread (`-t 1`, `-t 4,0`) that is often one of the tasks
# here: a worker's watcher, relay or reader, or a timer. Each hands it on rather
# than end with it or take it for a failure of its own. With one, the first thread
# is the interactive thread, and the task there is the caller waiting for the run.

# Atomic: set on the target's thread, read from whichever thread caught Ctrl-C.
mutable struct InterruptTarget
    @atomic task :: Union{Nothing,Task}
end

"""
    INTERRUPT_TARGET

`INTERRUPT_TARGET.task` is the task that an interrupt caught by one of this
package's tasks is handed to, or `nothing`. Whoever starts workers sets it for as
long as it wants those interrupts.
"""
const INTERRUPT_TARGET = InterruptTarget(nothing)

"""
    forward_interrupt(e) -> Bool

Throw `e` into [`INTERRUPT_TARGET`](@ref), once: the target is cleared as it is
thrown into, so the same Ctrl-C caught by a second task does not interrupt the
target's cleanup. The target is stuck to a thread, and is thrown into from that
thread, where it cannot be running: scheduling a task that is running on another
thread corrupts the scheduler. From another thread, the throw is handed to a task
on the target's, and `true` means it will happen unless the target ends first.
"""
function forward_interrupt(e::Exception)
    t = @atomic INTERRUPT_TARGET.task
    if t === nothing || t === current_task() || istaskdone(t) || !t.sticky
        return false
    end
    tid = Threads.threadid(t)
    tid == 0 && return false   # never scheduled, so on no thread yet
    tid == Threads.threadid() && return throw_into(t, e)
    on_thread(() -> throw_into(t, e), tid)
    return true
end

function throw_into(t::Task, e::Exception)
    istaskdone(t) && return false
    # Taken by exactly one of the tasks that caught the same Ctrl-C.
    (@atomicreplace INTERRUPT_TARGET.task t => nothing).success || return false
    return schedule_interrupt(t, e)
end

# Throw `e` into a task stuck to the current thread, without colliding with libuv.
# Two collisions happen if `schedule(t, e; error=true)` runs unguarded:
#   1. `uv_writecb_task` / `uv_shutdowncb_task` hold a raw pointer to a task parked in
#      bare `wait()` (`t.queue === nothing`) and call `schedule(t, status)` without
#      `error=true`, which throws `schedule: Task not runnable` into whichever task is
#      polling libuv if `t` was already queued onto a workqueue before its `finally`
#      cleared `uv_req_data`. When a started task has `t.queue === nothing`, wait on
#      this same thread for the callback to finish and re-enqueue `t` before throwing `e`.
#   2. `schedule(t, e; error=true)` removes `t` from `t.queue` (`list_deletefirst!`)
#      without holding the owning condition's lock. When `t` is waiting on a libuv
#      handle (`Timer`, `AsyncCondition`, `Process`, `TCPSocket`), libuv callbacks such
#      as `_uv_hook_close(::Timer)` run `notify(cond, ...)` on another thread under
#      `Base.iolock_begin()` / `Base.iolock_end()`. Taking `iolock` around the `t.queue`
#      check and `schedule(t, e; error=true)` serializes both against libuv (same lock
#      order `iolock -> runq` as libuv callbacks, and `schedule` never yields).
function _deferred_interrupt(t::Task, e::Exception)
    deadline = time() + 30.0
    step = 0
    while time() < deadline
        done = false
        Base.iolock_begin()
        try
            if istaskdone(t)
                done = true
            elseif t.queue !== nothing
                schedule(t, e; error=true)
                done = true
            end
        catch
            done = true
        finally
            Base.iolock_end()
        end
        done && return nothing
        try
            sleep(step < 250 ? 0.002 : 0.02)
        catch
        end
        step += 1
    end
    return nothing
end

function schedule_interrupt(t::Task, e::Exception)::Bool
    (t === current_task() || istaskdone(t)) && return false
    defer = false
    Base.iolock_begin()
    try
        istaskdone(t) && return false
        if t.queue === nothing
            istaskstarted(t) || return false
            defer = true
        else
            schedule(t, e; error=true)
            return true
        end
    catch
        return false
    finally
        Base.iolock_end()
    end
    defer && @async _deferred_interrupt(t, e)
    return defer
end

# `f` in a task stuck to thread `tid`, as `@async` sticks a task to the thread that
# starts it: while it runs, no other task stuck to that thread is running.
function on_thread(f, tid::Integer)
    tid_i = Int(tid)
    t = Task(f)
    t.sticky = true
    ccall(:jl_set_task_tid, Cint, (Any, Cint), t, Cint(tid_i - 1)) == 1 || error("Runtests: no thread $tid_i to run a task on")
    return schedule(t)
end

"""
    hold_thread(tid; limit = 2.0) -> Union{Nothing, Threads.Atomic{Int}}

Keep the tasks stuck to thread `tid` from running until [`release_thread`](@ref),
with a task stuck there that never waits. It takes the thread the next time the
task running there waits, and this waits for that, for `limit` seconds at most,
without waiting on a task or on the event loop, as an exit hook must. `nothing`
when `tid` is this thread, where no other task runs while this one does.
"""
function hold_thread(tid::Integer; limit::Real = 2.0)
    tid == Threads.threadid() && return nothing
    state = Threads.Atomic{Int}(0)   # 0 waiting for the thread, 1 holding it, 2 released
    on_thread(tid) do
        Threads.atomic_cas!(state, 0, 1) == 0 || return nothing
        while state[] == 1
            # Collection waits for every thread to reach a safepoint.
            GC.safepoint()
            Libc.systemsleep(0.005)
        end
    end
    deadline = time() + limit
    while state[] == 0 && time() < deadline
        GC.safepoint()
        Libc.systemsleep(0.001)
    end
    return state
end

"""
    release_thread(hold)

End a [`hold_thread`](@ref). Julia's `exit` from 1.14 waits for every thread to
reach a wait, so a hold must end before the exit hooks do.
"""
release_thread(hold::Union{Nothing, Threads.Atomic{Int}}) = (hold === nothing || (hold[] = 2); nothing)

"""
    after(f, seconds) -> Timer

`Timer(_ -> f(), seconds)`, except that an interrupt thrown into the timer's task
while it waits is handed on and the wait goes on: in `Timer`'s own task it would
end the task, and the call with it. Closing the timer cancels the call.
"""
function after(f, seconds::Real)
    timer = Timer(seconds)
    # Shielded: a timeout fires however the work it bounds is being cancelled.
    shielded(() -> Threads.@spawn call_when_due(f, timer))
    return timer
end

function call_when_due(f, timer::Timer)
    while true
        try
            wait(timer)
            break
        catch e
            is_interrupt(e) || return nothing   # closed: cancelled
            forward_interrupt(e)
        end
    end
    f()
    return nothing
end

# The signal on which the runtime prints every thread's backtrace and collects a
# short CPU profile: SIGINFO on the BSDs, SIGUSR1 on Linux. Windows has neither.
const INSPECT_SIGNAL = Sys.iswindows() ? nothing : Sys.isbsd() ? 29 : 10
# The runtime samples for `Profile.get_peek_duration()`, one second by default,
# and the report follows from a task, so the output needs a moment to appear.
const INSPECT_SECONDS = 2.5
const INSPECT_SECONDS_OVERRIDE = ScopedValue{Union{Nothing, Float64}}(nothing)

"""
    inspect!(w::Worker)

Ask a worker that is past its timeout where it is. The worker prints every
thread's backtrace, the backtrace of every live task and a short CPU profile,
which the coordinator relays like any other output. Does nothing on Windows.
"""
function inspect!(w::Worker)
    INSPECT_SIGNAL === nothing && return nothing
    process_running(w.process) || return nothing
    seconds = something(INSPECT_SECONDS_OVERRIDE[], INSPECT_SECONDS)
    seconds <= 0 && return nothing
    try
        kill(w.process, INSPECT_SIGNAL)   # the worker itself, not its process group
    catch e
        is_interrupt(e) && rethrow()
        return nothing
    end
    wait_exit(w.process, seconds)   # a worker that exits meanwhile needs no more time
    return nothing
end

function fail_futures!(w::Worker, cause::Exception)
    @lock w.lock begin
        for (_, fut) in w.futures
            close(fut.value, cause)
        end
        empty!(w.futures)
    end
    return nothing
end

"""
    terminate!(w::Worker, from::Symbol=:manual, cause::Exception=WorkerTerminatedException(w))

Kill the worker and fail everything waiting on it with `cause`. Safe to call from
several tasks at once and safe to call twice; only the first caller does the work.
Callers that are about to start a replacement should `wait(w)` afterwards, so
that the number of live processes never exceeds the configured cap.
"""
function terminate!(w::Worker, from::Symbol=:manual, cause::Exception=WorkerTerminatedException(w))
    (; success) = @atomicreplace w.terminated false => true
    success || return nothing
    @atomic w.ended_by = from
    fail_futures!(w, cause)
    # A worker that is already exiting (the coordinator closed the connection, or
    # the worker closed its own) gets a moment to finish. Signalled, it would report
    # the signal instead of the exit status it was about to give, and print a
    # backtrace for a crash that never happened.
    (w.closing || from === :connection_lost) && wait_exit(w.process, GRACEFUL_EXIT_SECONDS)
    if !process_exited(w.process)
        signal!(w.pid, w.process, Base.SIGTERM)
        if !wait_exit(w.process, TERM_GRACE_SECONDS)
            signal!(w.pid, w.process, Base.SIGKILL)
            wait_exit(w.process, KILL_WAIT_SECONDS) ||
                @error "Runtests: worker $(w.pid) is still alive $(KILL_WAIT_SECONDS)s after SIGKILL; giving up on it"
        end
    end
    untrack!(w.process)
    close(w.socket)
    return nothing
end

function watch_and_terminate!(w::Worker)
    # This task records the process's end, so it waits on through an interrupt.
    while true
        try
            wait(w.process)
            break
        catch e
            is_interrupt(e) || rethrow()
            forward_interrupt(e)
        end
    end
    terminate!(w, w.closing ? :close : :process_exit)
    end_group!(w)
    close_input(w.process)
    w.on_exit === nothing && return nothing
    try
        w.on_exit(w)
    catch e
        is_interrupt(e) && return forward_interrupt(e)
        @error "Runtests: recording the exit of worker $(w.pid) failed" exception = (e, catch_backtrace())
    end
    return nothing
end

"""
    kill!(w; exiting = false)

Stop the worker now, without the grace `terminate!` allows: an interrupt is someone
asking for their terminal back, and across a pool the graceful windows add up to
most of a minute. Safe on a worker already being torn down, which is the common
case.

`exiting`, from an exit hook: the worker is marked as stopped by the interrupt and
signalled, and nothing else, since everything else can wait. Julia 1.12 runs the
exit hooks on Ctrl-C from wherever its first thread was, where a wait on a lock or
on the event loop, as closing the connection is, can last forever.
"""
function kill!(w::Worker; exiting::Bool = false)
    (; success) = @atomicreplace w.terminated false => true
    success && (@atomic w.ended_by = :interrupt)
    exiting || fail_futures!(w, WorkerTerminatedException(w))
    try
        process_exited(w.process) || signal!(w.pid, w.process, Base.SIGKILL)
    catch e
        is_interrupt(e) && rethrow()
        # Already gone, or never ours to signal. Either way there is nothing left
        # to stop, and an interrupt is not the moment to complain about it.
    end
    exiting && return nothing
    # What `terminate!` would do on its way out, which it skips for a worker
    # already marked terminated.
    untrack!(w.process)
    close(w.socket)
    return nothing
end

# Closing the connection is the shutdown request; `terminate!` gives the worker a
# moment to act on it before signalling.
function Base.close(w::Worker)
    @atomic w.closing = true
    close(w.socket)
    terminate!(w, :close)
    wait(w)
    return nothing
end

# Never throws: by now the worker is being torn down, and a task that failed on the
# way out has reported itself. Throwing would take down the slot and its queue.
function Base.wait(w::Worker)
    for t in (w.process_watch, w.messages)
        try
            wait(t)
        catch e
            is_interrupt(e) && rethrow()
        end
    end
    # The worker and its process group are gone by now, but the relay ends at EOF,
    # which a process that left the group and holds the pipe can put off for as long
    # as it runs. What the worker wrote has been read by then, or never will be.
    if !istaskdone(w.output)
        timer = Timer(_ -> close(w.process.out), GRACEFUL_EXIT_SECONDS)
        try
            wait(w.output_done)
        finally
            close(timer)
        end
    end
    try
        wait(w.output)
    catch e
        is_interrupt(e) && rethrow()
    end
    return nothing
end

# A worker loads Runtests, of which this is a part, by UUID rather than by name.
# `using Runtests` at the top level of the worker's `Main` needs the package in the
# active project's `[deps]`, which an environment directory's need not have;
# `Base.require` on the `PkgId` finds it through the load path either way.
const PKGID = Base.PkgId(Base.moduleroot(@__MODULE__))

# What separates the entries of a path list in an environment variable.
const PATHSEP = Sys.iswindows() ? ";" : ":"

# Bound as a constant in `Main`, which a later `using Runtests` there, in an `init`
# expression say, takes for the same module; a plain global it would refuse.
worker_startup_code(connect_timeout::Real) = string(
    "const Runtests = Base.require(Base.PkgId(Base.UUID(\"", PKGID.uuid, "\"), \"", PKGID.name, "\")); ",
    "Runtests.", nameof(@__MODULE__), ".startworker(", connect_timeout, ")")

struct WorkerProcess
    pid::Int32
    proc::Base.Process
    job::Ptr{Cvoid}
    cookie::String
    began::Float64
end

"""
    spawn_worker_process(; julia_args, threads, env, extra_env, dir, project, connect_timeout, color) -> WorkerProcess

Launch the OS process for a worker and write its handshake cookie to stdin without
waiting for it to finish booting or connecting over TCP. Splitting process spawn from
[`connect_worker`](@ref) lets the coordinator start worker processes synchronously before
environment resolution and precompilation (avoiding concurrent `uv_spawn` / `ENV` races)
and connect once setup finishes.
"""
function spawn_worker_process(;
        julia_args::Vector{String}=String[],
        threads::String="2,1",
        env::AbstractDict=ENV,
        extra_env=Pair{String,String}[],
        dir::String=pwd(),
        project::Union{Nothing,String}=Base.ACTIVE_PROJECT[],
        connect_timeout::Int=60,
        color::Bool=false,
    )
    began = time()
    env = Dict{String,String}(env)
    for (k, v) in extra_env
        env[k] = v
    end
    haskey(env, "JULIA_LOAD_PATH") || (env["JULIA_LOAD_PATH"] = join(LOAD_PATH, PATHSEP))
    haskey(env, "JULIA_DEPOT_PATH") || (env["JULIA_DEPOT_PATH"] = join(DEPOT_PATH, PATHSEP))
    project === nothing || haskey(env, "JULIA_PROJECT") || (env["JULIA_PROJECT"] = project)
    # Every worker would otherwise start a BLAS thread pool sized for the whole machine.
    haskey(env, "OPENBLAS_NUM_THREADS") || (env["OPENBLAS_NUM_THREADS"] = "1")
    color_arg = color ? "yes" : "no"
    # A worker runs the suite's code and nothing else: no startup file, because a
    # developer's own is not part of the tests, and no history file, because a
    # worker has no REPL to record.
    cmd = `$(Base.julia_cmd()) --threads=$threads --startup-file=no --history-file=no
           --color=$color_arg $julia_args -e $(worker_startup_code(connect_timeout))`
    proc = track!(open(detach(setenv(addenv(cmd, env), dir=dir)), "r+"))
    # A process that fails at startup can be gone already, and a process that has
    # exited has no pid to give; `read_port` below then says how it ended.
    pid = try
        Int32(getpid(proc))
    catch e
        # Interrupted here, the process would be left waiting for a cookie.
        is_interrupt(e) && (shielded(() -> (kill(proc, Base.SIGKILL); wait_exit(proc, KILL_WAIT_SECONDS); untrack!(proc))); rethrow())
        Int32(0)
    end
    job = worker_job(pid)
    cookie = bytes2hex(rand(UInt8, COOKIE_BYTES ÷ 2))
    try
        # The cookie is the only thing the worker ever reads from its stdin. The pipe
        # stays open while the worker runs: its end-of-file is how the worker learns
        # that this process is gone (see `watch_coordinator`).
        try
            println(proc, cookie)
        catch e
            e isa Base.IOError || rethrow()   # the process is already gone; `read_port` reports that
        end
    catch
        abort_worker_process!(WorkerProcess(pid, proc, job, cookie, began))
        rethrow()
    end
    return WorkerProcess(pid, proc, job, cookie, began)
end

# Kill and reap a worker process that was never connected into a `Worker`.
function abort_worker_process!(wp::WorkerProcess)
    shielded() do
        try
            signal!(wp.pid, wp.proc, Base.SIGKILL)
        catch
        end
        try
            wait_exit(wp.proc, KILL_WAIT_SECONDS)
        catch
        end
        untrack!(wp.proc)
        end_job!(wp.job)
        close_input(wp.proc)
    end
    return nothing
end

# Connect to an already-spawned `WorkerProcess`, returning `(worker, ready_timestamp)`.
# `_connect_worker` avoids specializing on every caller's IO/callback closure types so
# the first worker start hits the precompiled method directly.
# Concrete boxed helpers so `_connect_worker` and `with_timeout` spawn one monomorphic
# task body regardless of the caller's IO type or callback functor types.
function _connect_port_and_socket(proc::Base.Process, redirect_io::Base.RefValue{Any}, pid::Int32,
                                  redirect_fn::Base.RefValue{Any}, cookie::String)::Tuple{Sockets.TCPSocket, Float64}
    port, ts = read_port(proc, redirect_io[]::IO, pid, redirect_fn[])
    conn = Sockets.connect(Sockets.localhost, port)
    Sockets.nagle(conn, false)
    Sockets.quickack(conn, true)
    write(conn, cookie)
    return (conn, ts)
end

struct _ConnectBody
    proc::Base.Process
    redirect_io::Base.RefValue{Any}
    pid::Int32
    redirect_fn::Base.RefValue{Any}
    cookie::String
end
(b::_ConnectBody)() = _connect_port_and_socket(b.proc, b.redirect_io, b.pid, b.redirect_fn, b.cookie)

function _run_redirect_task(redirect_io::Base.RefValue{Any}, worker::Worker,
                            redirect_fn::Base.RefValue{Any}, proc::Base.Process,
                            on_output_done::Base.RefValue{Any})
    return redirect_worker_output(redirect_io[]::IO, worker, redirect_fn[], proc, on_output_done[])
end

function _connect_worker(
        wp::WorkerProcess,
        connect_timeout::Int,
        @nospecialize(redirect_io::IO),
        @nospecialize(redirect_fn),
        @nospecialize(on_exit),
        @nospecialize(on_output_done),
    )::Tuple{Worker, Float64}
    pid, proc, job, cookie = wp.pid, wp.proc, wp.job, wp.cookie
    io_box = Ref{Any}(redirect_io)
    fn_box = Ref{Any}(redirect_fn)
    done_box = Ref{Any}(on_output_done)
    sock::Union{Nothing, Sockets.TCPSocket} = nothing
    w::Union{Nothing, Worker} = nothing
    try
        s, ready_ts = with_timeout(_ConnectBody(proc, io_box, pid, fn_box, cookie),
                                   connect_timeout)::Tuple{Sockets.TCPSocket, Float64}
        sock = s
        worker = Worker(ReentrantLock(), ReentrantLock(), IOBuffer(; sizehint = 1024), Int(pid), proc, s,
                        Base.Event(), Task(nothing), Task(nothing), Task(nothing),
                        Dict{UInt64,Future}(), UInt64(0), false, false, :none, job, on_exit)
        w = worker
        # Shielded: these watch the worker until it has gone, which on Ctrl-C is
        # what the caller's teardown waits for.
        shielded() do
            worker.process_watch = Threads.@spawn watch_and_terminate!(worker)
            worker.output = Threads.@spawn _run_redirect_task(io_box, worker, fn_box, proc, done_box)
            worker.messages = Threads.@spawn process_responses(worker)
        end
        now_t = time()
        ready = (isfinite(ready_ts) && ready_ts > 0.0) ? clamp(ready_ts, wp.began, now_t) : now_t
        return worker, ready
    catch
        sock_c = sock
        w_c = w
        shielded() do
            try
                signal!(pid, proc, Base.SIGKILL)
            catch
            end
            sock_c !== nothing && close(sock_c)
            # The job and the worker's stdin are the worker's to end once it exists; until
            # then, they are here. Reap `proc` so an interrupted connect leaves no live pid.
            if w_c !== nothing
                terminate!(w_c, :start_failed)
                end_group!(w_c)
                wait(w_c)
            else
                try
                    wait_exit(proc, KILL_WAIT_SECONDS)
                catch
                end
                untrack!(proc)
                end_job!(job)
                close_input(proc)
            end
        end
        rethrow()
    end
end

default_redirect_fn(io, pid, line) = println(io, "      worker ", pid, " | ", line)

function connect_worker(
        wp::WorkerProcess;
        connect_timeout::Int=60,
        @nospecialize(redirect_io::IO=stdout),
        @nospecialize(redirect_fn=default_redirect_fn),
        @nospecialize(on_exit=nothing),
        @nospecialize(on_output_done=nothing),
    )::Tuple{Worker, Float64}
    return _connect_worker(wp, connect_timeout, redirect_io, redirect_fn, on_exit, on_output_done)
end

"""
    Worker(; julia_args, threads, env, extra_env, dir, project, connect_timeout, redirect_io, redirect_fn, on_exit, on_output_done)

Start a worker process and connect to it.
"""
function Worker(;
        julia_args::Vector{String}=String[],
        threads::String="2,1",
        env::AbstractDict=ENV,
        extra_env=Pair{String,String}[],
        dir::String=pwd(),
        project::Union{Nothing,String}=Base.ACTIVE_PROJECT[],
        connect_timeout::Int=60,
        @nospecialize(redirect_io::IO=stdout),
        @nospecialize(redirect_fn=default_redirect_fn),
        @nospecialize(on_exit=nothing),
        @nospecialize(on_output_done=nothing),
    )
    wp = spawn_worker_process(;
        julia_args, threads, env, extra_env, dir, project, connect_timeout,
        color = get(redirect_io, :color, false),
    )
    w, _ = connect_worker(wp; connect_timeout, redirect_io, redirect_fn, on_exit, on_output_done)
    return w
end

# The worker's stdin, closed once the worker has ended. A watch still in its group
# then ends what is left of the group (see `watch_coordinator`).
function close_input(proc::Base.Process)
    try
        close(proc.in)
    catch e
        is_interrupt(e) && rethrow()
    end
    return nothing
end

# The worker announces the port it listens on (and optionally the Unix timestamp when it
# became ready); anything it prints before that is relayed like any other output. `eof`
# blocks until there is a line or the pipe is closed, so a worker that dies before it is
# ready is reported at once.
function read_port(proc::Base.Process, @nospecialize(io::IO), pid::Int32, @nospecialize(fn))::Tuple{Int, Float64}
    while !eof(proc)
        line = readline(proc)
        m = match(r"runtestsworker:(\d+)(?:\s+([0-9.eE+-]+))?", line)
        if m !== nothing
            port = parse(Int, m.captures[1]::AbstractString)
            ts = m.captures[2] === nothing ? 0.0 : something(tryparse(Float64, m.captures[2]::AbstractString), 0.0)
            return port, ts
        end
        isempty(line) || (fn(io, pid, line); flush(io))
    end
    wait(proc)
    error("the worker process ", exit_description(proc), " before it was ready")
end

function _run_with_timeout_task(result::Channel{Any}, f_box::Base.RefValue{Any})
    r = try
        Some(f_box[]())
    catch e
        is_interrupt(e) && forward_interrupt(e)
        CapturedException(e, catch_backtrace())
    end
    try
        put!(result, r)
    catch e
        # Closed by the timer: the caller has already given up. Interrupted, the
        # caller is woken by the target the interrupt goes to.
        is_interrupt(e) && forward_interrupt(e)
    end
    return nothing
end

# The result travels through a channel rather than a condition: a condition's
# notify is lost when nobody is waiting yet, and the task can finish before the
# caller reaches the wait.
function with_timeout(@nospecialize(f), timeout::Real)
    result = Channel{Any}(1)
    f_box = Ref{Any}(f)
    Threads.@spawn _run_with_timeout_task(result, f_box)
    timer = after(timeout) do
        close(result, ErrorException("timed out after $timeout seconds"))
    end
    try
        r = take!(result)
        # An interrupt stays one, so the caller does not take it for a failed start.
        r isa CapturedException && throw(is_interrupt(r.ex) ? r.ex : r)
        return something(r)
    finally
        close(timer)
    end
end

# `eof` blocks until there is a line or the pipe is closed, and the partial last
# line of a worker that was killed comes back from `readline`: nothing is polled
# for and nothing is lost.
function redirect_worker_output(@nospecialize(io::IO), w::Worker, @nospecialize(fn),
                                proc::Base.Process, @nospecialize(on_output_done) = nothing)
    try
        while true
            try
                while !eof(proc)
                    line = readline(proc)
                    isempty(line) || (fn(io, w.pid, line); flush(io))
                end
                return nothing
            catch e
                # `eof` and `readline` wait on the pipe's buffer and take nothing from it
                # until a line is whole, so an interrupt loses no output.
                is_interrupt(e) && (forward_interrupt(e); continue)
                # Without a relay the worker blocks as soon as the pipe fills, so it
                # cannot be kept.
                @error "Runtests: could not relay the output of worker $(w.pid); terminating it" exception=(e, catch_backtrace())
                terminate!(w, :output_error, e)
                return nothing
            end
        end
    finally
        try
            on_output_done === nothing || on_output_done()
        catch e
            is_interrupt(e) && rethrow()
        end
        notify(w.output_done)
    end
end

function process_responses(w::Worker)
    reader = FrameReader()
    try
        while true
            frame = read_message(w.socket, reader)
            fut = @lock w.lock pop!(w.futures, frame.id, nothing)
            if fut === nothing
                # A reply to a request that `terminate!` has already failed is
                # expected. Any other unmatched reply means the two sides disagree
                # about the conversation, and the stream cannot be trusted.
                w.terminated && break
                error("worker $(w.pid) replied to a request that was never made (id $(frame.id))")
            end
            if frame.error !== nothing
                close(fut.value, ErrorException(string(
                    "the reply from worker ", w.pid, " could not be deserialized on the coordinator (",
                    sprint(showerror, frame.error), "). Test results travel between processes, so ",
                    "everything they hold must be of a type the coordinator knows; a custom ",
                    "AbstractTestSet or exception type defined inside a test is the usual cause.")))
            elseif frame.kind === KIND_RESULT
                # The waiter may have given up and closed the channel, as a request
                # past its deadline does: the reply is late, not wrong. `put!` then
                # raises whatever reason the channel was closed with.
                try
                    put!(fut.value, frame.payload)
                catch e
                    isopen(fut.value) && rethrow()
                end
            elseif frame.kind === KIND_ERROR
                close(fut.value, RemoteException(w.pid, string(frame.payload)::String))
            else
                error("worker $(w.pid) sent a reply of unknown kind $(frame.kind)")
            end
        end
    catch e
        if is_interrupt(e)
            # A large payload is read straight into its buffer, so a read cut short
            # has taken bytes the next one would need: the connection is done. The
            # target the interrupt went to takes the worker down with the rest; with
            # none, it goes now, or its requests would wait for replies nobody reads.
            forward_interrupt(e) || kill!(w)
        elseif e isa EOFError || e isa Base.IOError
            terminate!(w, w.closing ? :close : :connection_lost)   # the coordinator closed it, or the worker died
        else
            @error "Runtests: protocol error with worker $(w.pid); terminating it" exception=(e, catch_backtrace())
            terminate!(w, :protocol_error, e)
        end
    end
    return nothing
end

"""
    remote_eval(w::Worker, expr) -> Future

Evaluate `expr` in the worker's `Main`. Fetching the future returns `nothing`, or
throws a [`RemoteException`](@ref) carrying the worker's error message.
"""
remote_eval(w::Worker, expr::Expr) =
    send_request(w, KIND_EVAL, expr.head === :block ? Expr(:toplevel, expr.args...) : expr)
remote_eval(w::Worker, expr) = send_request(w, KIND_EVAL, expr)

remote_fetch(w::Worker, expr) = fetch(remote_eval(w, expr))

"""
    remote_run(w::Worker, spec) -> Future

Run one test item on the worker. Fetching the future returns the worker's
`ItemResult`, or throws a [`RemoteException`](@ref).
"""
remote_run(w::Worker, spec) = send_request(w, KIND_RUN, spec)

"""
    remote_end(w::Worker, spec, test_end::Expr) -> Future

Evaluate a profile's test-end expression on the worker, after the item `spec`
describes. Fetching the future returns an `ItemResult` holding whatever the
expression recorded or threw.
"""
remote_end(w::Worker, spec::ItemSpec, test_end::Expr) = send_request(w, KIND_END, (EndSpec(spec), test_end))
remote_end(w::Worker, spec::EndSpec, test_end::Expr) = send_request(w, KIND_END, (spec, test_end))

"""
    remote_finish(w::Worker, index, attempt, collect) -> Future

Run the producers attempt `attempt` at item `index` registered on the worker, when
`collect`, and let go of them. Fetching the future returns what
[`finish_artifacts`](@ref) returns, or throws a [`RemoteException`](@ref).
"""
remote_finish(w::Worker, index::Integer, attempt::Integer, collect::Bool) =
    send_request(w, KIND_FINISH, (Int32(index), Int8(attempt), collect))

"""
    remote_activate(w::Worker, project, load_path) -> Future

Switch the worker's active project and `LOAD_PATH` (and the matching `JULIA_PROJECT` /
`JULIA_LOAD_PATH` environment variables) before running `init` or test items. Used when a
worker is pre-spawned during environment resolution and precompilation.
"""
remote_activate(w::Worker, project::AbstractString, load_path::Vector{String}) =
    send_request(w, KIND_ACTIVATE, (String(project), load_path))

function send_request(w::Worker, kind::UInt8, payload)
    id = @atomic w.next_id += 1
    fut = Future(id, Channel{Any}(1))
    @lock w.write_lock begin
        # A payload that will not serialize leaves nothing registered.
        buf = encode_message!(w.write_buf, id, kind, payload)
        # Registered under the lock that `terminate!` sweeps futures under, together
        # with the `terminated` check: a future is either swept or never registered,
        # never left waiting for a reply that cannot come.
        @lock w.lock begin
            w.terminated && throw(WorkerTerminatedException(w))
            w.futures[id] = fut
        end
        try
            write(w.socket, @view buf.data[1:buf.size])
        catch e
            @lock w.lock delete!(w.futures, id)
            w.terminated && throw(WorkerTerminatedException(w))
            rethrow()
        finally
            buf.size > MAX_RETAINED_BUFFER && (w.write_buf = IOBuffer(; sizehint = 1024))
        end
    end
    return fut
end

### Worker side ############################################################

"""
    watch_coordinator(pipe)

End the worker's process group once the coordinator is gone. `pipe` is the worker's
stdin, which the coordinator holds open for as long as either of them runs, so it
reads end-of-file once the coordinator has exited, however it exited. A coordinator
killed outright runs no teardown, and a worker in an item that never returns would
run on, and what the item started with it. The watch is a shell of its own in the
worker's group: it acts whatever the worker is doing, and while it waits the group
has a member, so its id cannot pass to another group before the kill. It is no child
of the worker's, the shell that starts it having exited, so the processes counted as
the worker's and what its items started do not include it.

Unix only: on Windows the job object that holds the worker does this (see
[`worker_job`](@ref)). Without a shell, the worker says so and runs without the watch.
"""
function watch_coordinator(pipe::IO)
    Sys.iswindows() && return nothing
    # `detach` made the worker the leader of a group of its own. The pipe is read
    # through descriptor 3: a shell without job control gives what it runs in the
    # background `/dev/null` for its stdin.
    script = string("exec 3<&0; (while read -r _ <&3; do :; done; kill -s KILL -- -", getpid(), ") &")
    try
        run(pipeline(`/bin/sh -c $script`; stdin = pipe, stdout = devnull, stderr = devnull); wait = false)
    catch e
        println(stdout, "Runtests worker: cannot watch for the coordinator's exit, so this worker outlives ",
                "a coordinator killed outright: ", sprint(showerror, e))
    end
    return nothing
end

"""
    startworker(connect_timeout)

The worker process's entry point. `connect_timeout` is how long to wait for the
coordinator before giving up.
"""
function startworker(connect_timeout::Real)
    cookie = readline(stdin)
    watch_coordinator(stdin)
    redirect_stdin(devnull)
    close(stdin)
    redirect_stderr(stdout)   # one ordered stream for the coordinator to relay
    install_inspection_hook()
    quiet_temp_cleanup_at_exit()
    port, server = listenany(Sockets.localhost, UInt16(rand(10000:50000)))
    println(stdout, "runtestsworker:", port, " ", time())
    flush(stdout)
    # A coordinator that dies between spawning this process and connecting to it
    # would otherwise leave it waiting forever.
    deadline = Timer(connect_timeout) do _
        println(stdout, "Runtests worker: no coordinator connected within $(connect_timeout)s; exiting")
        exit(1)
    end
    sock = accept_coordinator(server, cookie)
    close(server)   # exactly one connection is ever served
    close(deadline)
    try
        serve_requests(sock)
    catch e
        println(stdout, "Runtests worker: protocol error; exiting")
        showerror(stdout, e, catch_backtrace())
        println(stdout)
        exit(1)
    end
    exit(0)
end

"""
    accept_coordinator(server, cookie) -> TCPSocket

The first connection to `server` that presents `cookie`. Any other is closed and the
wait goes on: whatever else on the machine connects first, a port scanner or an
endpoint agent, would otherwise take the worker's one connection and leave the
coordinator nothing to connect to. A connection that neither presents the cookie nor
closes holds the wait until the worker's deadline.
"""
function accept_coordinator(server, cookie::AbstractString)
    expected = codeunits(cookie)
    while true
        sock = accept(server)
        presented = try
            read!(sock, Vector{UInt8}(undef, length(expected)))
        catch e
            (e isa EOFError || e isa Base.IOError) || rethrow()
            nothing
        end
        if presented == expected
            Sockets.nagle(sock, false)
            Sockets.quickack(sock, true)
            return sock
        end
        close(sock)
    end
end

"""
    wide_display(f)

Run `f` with a display size no terminal has. A worker's output is a pipe, which
`displaysize` calls eighty columns wide, and a profile report laid out to that
width cuts off the part that names what ran.
"""
wide_display(f) = withenv(f, "COLUMNS" => "10000", "LINES" => "10000")

"""
    quiet_temp_cleanup_at_exit()

On Windows, a library loaded from a temporary directory cannot be deleted while the
process that loaded it lives, as an FMU's is. Julia's exit tries to delete each such
directory anyway, warns that it could not, and from 1.12 deletes it from a process
that outlives this one. The warning reports a failure that Julia then repairs, so
from 1.12 the worker leaves it out. The hook that does so is registered after
Julia's own, and so runs before it.
"""
function quiet_temp_cleanup_at_exit()
    (Sys.iswindows() && isdefined(Base.Filesystem, :temp_cleanup_postprocess)) || return nothing
    atexit(() -> Logging.global_logger(WithoutTempCleanup(Logging.global_logger())))
    return nothing
end

# `inner`, without the warnings of `Base.Filesystem` that a temporary path could not be
# deleted. Everything else it says in their group, `:file`, goes through: its errors
# that a `mktemp` or `mktempdir` block could not clean up are not repaired later.
struct WithoutTempCleanup <: Logging.AbstractLogger
    inner::Logging.AbstractLogger
end
Logging.min_enabled_level(l::WithoutTempCleanup) = Logging.min_enabled_level(l.inner)
Logging.shouldlog(l::WithoutTempCleanup, level, _module, group, id) = Logging.shouldlog(l.inner, level, _module, group, id)
function Logging.handle_message(l::WithoutTempCleanup, level, message, _module, group, id, file, line; kwargs...)
    level == Logging.Warn && _module === Base.Filesystem && group === :file &&
        startswith(string(message), "Failed to clean up temporary path") && return nothing
    return Logging.handle_message(l.inner, level, message, _module, group, id, file, line; kwargs...)
end
Logging.catch_exceptions(l::WithoutTempCleanup) = Logging.catch_exceptions(l.inner)

# On SIGINFO or SIGUSR1 the runtime prints every thread's backtrace and collects a
# short CPU profile, which `Profile` reports afterwards from a task. In a deadlock
# the blocked tasks matter and no thread runs them, so their backtraces go first.
# Best effort: a worker without the hook is still a worker.
function install_inspection_hook()
    INSPECT_SIGNAL === nothing && return nothing
    try
        Profile = Base.require(Base.PkgId(Base.UUID("9abbd945-dff8-562f-b5e8-e1ebf5ef1b79"), "Profile"))
        report = Profile.peek_report[]
        Profile.peek_report[] = function ()
            ccall(:jl_print_task_backtraces, Cvoid, (Cint,), 0)
            wide_display(report)
        end
    catch e
        println(stdout, "Runtests worker: task backtraces on timeout are unavailable: ", sprint(showerror, e))
    end
    return nothing
end

# Requests run on this task one after another, and a reply is written before the
# next request is read.
function serve_requests(io::IO)
    reader = FrameReader()
    outbuf = IOBuffer(; sizehint = 1024)
    while true
        frame = try
            read_message(io, reader)
        catch e
            # The coordinator closed the connection, or is gone: the request to exit.
            (e isa EOFError || e isa Base.IOError) && return nothing
            rethrow()
        end
        kind, payload = handle_request(frame)
        encode_reply!(outbuf, frame.id, kind, payload)
        write(io, @view outbuf.data[1:outbuf.size])
        outbuf.size > MAX_RETAINED_BUFFER && (outbuf = IOBuffer(; sizehint = 1024))
    end
end

function activate_worker(project::String, load_path::Vector{String})
    copy!(LOAD_PATH, load_path)
    ENV["JULIA_LOAD_PATH"] = join(load_path, PATHSEP)
    if isempty(project)
        Base.set_active_project(nothing)
        delete!(ENV, "JULIA_PROJECT")
    else
        Base.set_active_project(project)
        ENV["JULIA_PROJECT"] = project
    end
    return nothing
end

function handle_request(frame::Frame)
    frame.error === nothing ||
        return KIND_ERROR, "the request could not be deserialized on the worker: " * format_error(frame.error)
    kind = frame.kind
    prefix = ""
    try
        if kind === KIND_EVAL
            Core.eval(Main, frame.payload)
            return KIND_RESULT, nothing
        elseif kind === KIND_RUN
            prefix = "the worker could not run this test item: "
            spec = frame.payload
            println(stdout, record_run(spec)); flush(stdout)
            result = run_item(spec)
            println(stdout, record_done(spec, result)); flush(stdout)
            return KIND_RESULT, result
        elseif kind === KIND_END
            prefix = "the worker could not run the `test_end` expression: "
            spec, test_end = frame.payload
            return KIND_RESULT, run_test_end(spec, test_end)
        elseif kind === KIND_FINISH
            prefix = "the worker could not collect this attempt's artifacts: "
            index, attempt, collect = frame.payload
            return KIND_RESULT, finish_artifacts(index, attempt, collect)
        elseif kind === KIND_ACTIVATE
            prefix = "the worker could not activate its test environment: "
            project, load_path = frame.payload
            activate_worker(project, load_path)
            return KIND_RESULT, nothing
        end
    catch e
        return KIND_ERROR, prefix * format_error(e, catch_backtrace())
    end
    error("request of unknown kind $(kind)")
end

# A reply that cannot be serialized becomes an error that says so; a String
# always can be.
function encode_reply!(buf::IOBuffer, id::UInt64, kind::UInt8, payload)
    try
        return encode_message!(buf, id, kind, payload)
    catch e
        return encode_message!(buf, id, KIND_ERROR, string(
            "the worker could not serialize the result of this test item (", format_error(e),
            "). Test results travel between processes, so everything they hold must be serializable."))
    end
end

encode_reply(id::UInt64, kind::UInt8, payload) = take!(encode_reply!(IOBuffer(), id, kind, payload))

# `showerror` in the latest world, so a method the test item defined for its own
# exception type is used; and never a second failure on top of the first.
function format_error(e, bt=nothing)
    try
        return sprint() do io
            bt === nothing ? Base.invokelatest(showerror, io, e) : Base.invokelatest(showerror, io, e, bt)
        end
    catch
        return string(typeof(e))
    end
end

