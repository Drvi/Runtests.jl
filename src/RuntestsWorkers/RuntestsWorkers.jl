"""
    RuntestsWorkers

The part of Runtests that runs inside a worker process: the protocol between the
coordinator and a worker, the types that cross it, and `run_item`. A worker loads all
of Runtests, which takes it little longer than this part alone, because Runtests
loads `Pkg` only when it builds an environment, which a worker never does.

Test code reaches this package through Runtests: `Runtests.current_testitem()`,
`Runtests.on_failure()` and `Runtests.artifacts_dir()` are defined here.
"""
module RuntestsWorkers

@static if isdefined(Base, :ScopedValues)
    using Base.ScopedValues: ScopedValue, with
    using Logging: Logging, ConsoleLogger, with_logger
else
    using ScopedValues: ScopedValue, with, with_logger
    using Logging: Logging, ConsoleLogger
end
using Random: Random
using Serialization
using Sockets
using Test: Test

# Ctrl-C arrives as an `InterruptException`, thrown into whichever task thread 1 last
# ran; from Julia 1.14, as a `CancellationRequest` at the next wait of every task the
# foreground's cancellation token governs, a token that tasks inherit from the scope
# they are started in.
@static if isdefined(Base, :CancellationRequest)
    is_interrupt(@nospecialize(e)) = e isa InterruptException || e isa Base.CancellationRequest
else
    is_interrupt(@nospecialize(e)) = e isa InterruptException
end

"""
    shielded(f)

Run `f` out of reach of the caller's cancellation token, from Julia 1.14: a task
started inside is not cancelled along with the caller's work, and cleanup inside
completes while that work is being cancelled, where every wait would otherwise
throw again. Before 1.14, `f()`.
"""
@static if isdefined(Base, :CANCEL_TOKEN)
    shielded(f) = with(f, Base.CANCEL_TOKEN => nothing)
else
    shielded(f) = f()
end

# `OncePerProcess{T}(f)`: a callable that runs `f` at most once per process and returns
# its value. Base's from Julia 1.12, and on 1.11 this one; Runtests imports it from
# here. A value worked out while precompiling is not kept, because the process that
# loads the cache is another.
@static if isdefined(Base, :OncePerProcess)
    const OncePerProcess = Base.OncePerProcess
else
    mutable struct OncePerProcess{T, F}
        @atomic value::Union{Nothing, Some{T}}
        const f::F
        const lock::ReentrantLock
        OncePerProcess{T, F}(f::F) where {T, F} = new{T, F}(nothing, f, ReentrantLock())
    end
    OncePerProcess{T}(f::F) where {T, F} = OncePerProcess{T, F}(f)
    function (once::OncePerProcess{T})() where {T}
        v = @atomic :acquire once.value
        v === nothing || return something(v)
        @lock once.lock begin
            v = @atomic :monotonic once.value
            v === nothing || return something(v)
            r = once.f()::T
            ccall(:jl_generating_output, Cint, ()) == 0 && @atomic :release once.value = Some(r)
            return r
        end
    end
end

include("runitem.jl")
include("artifacts.jl")
include("workers.jl")

using PrecompileTools: @setup_workload, @compile_workload

# `precompile(f, types)`, or an error when it does not take. `precompile` returns
# `false` quietly for a signature that no longer matches a method, and this runs at
# build time, so a stale entry fails the build. Abstract argument types (`Function`,
# `IO`) cannot be specialized for and do not belong in the list.
function precompile_or_throw(@nospecialize(f), @nospecialize(types::Tuple))
    precompile(f, types) && return nothing
    error(
        "cannot precompile `", f, types, "`: no method matches that signature, or it ",
        "names an abstract argument type the compiler cannot specialize for"
    )
end

# What a worker does from its first instant. Listed once so the workload and the
# test that guards it agree on what is covered.
const PRECOMPILE_SIGNATURES = (
    (run_item, (ItemSpec,)),
    (run_test_end, (ItemSpec, Expr)),
    (run_test_end, (EndSpec, Expr)),
    (handle_request, (Frame,)),
    (send_request, (Worker, UInt8, ItemSpec)),
    (send_request, (Worker, UInt8, Tuple{EndSpec, Expr})),
    (send_request, (Worker, UInt8, Tuple{Int32, Int8, Bool})),
    (send_request, (Worker, UInt8, Tuple{String, Vector{String}})),
    (remote_run, (Worker, ItemSpec)),
    (remote_end, (Worker, ItemSpec, Expr)),
    (remote_finish, (Worker, Int32, Int8, Bool)),
    (remote_activate, (Worker, String, Vector{String})),
    (activate_worker, (String, Vector{String})),
    (finish_artifacts, (Int32, Int8, Bool)),
    (process_responses, (Worker,)),
    (read_message, (IOBuffer,)),
    (read_message, (TCPSocket, FrameReader)),
    (terminate!, (Worker, Symbol)),
    (watch_coordinator, (Base.PipeEndpoint,)),
    (_connect_worker, (WorkerProcess, Int, Base.DevNull, typeof(default_redirect_fn), Nothing, Nothing)),
    (_connect_port_and_socket, (Base.Process, Base.RefValue{Any}, Int32, Base.RefValue{Any}, String)),
    (_run_with_timeout_task, (Channel{Any}, Base.RefValue{Any})),
    (_run_redirect_task, (Base.RefValue{Any}, Worker, Base.RefValue{Any}, Base.Process, Base.RefValue{Any})),
    (put!, (Channel{Any}, ItemResult)),
    (put!, (Channel{Any}, Nothing)),
    (eval_block!, (Test.DefaultTestSet, ItemSpec, Expr, String, Nothing, AttemptArtifacts)),
    (_release_globals!, (Module, Symbol)),
    (kill_leftovers, ()),
)

# The workload does not *run* a test item: that evaluates code into `Main`, and a
# module left there at precompile time makes Julia warn that incremental
# compilation may be broken. `run_item` is precompiled by signature instead.
@setup_workload begin
    body = quote
        x = 1 + 1
        @test x == 2
    end
    spec = ItemSpec(Int32(1), "precompile", "precompile.jl", Int32(1), body, false, false,
                    "", :default, Int8(1), false, "", UInt64(1), "")
    @compile_workload begin
        ts = Test.DefaultTestSet("precompile")
        Test.record(ts, Test.Pass(:test, :(1 == 1), nothing, true, LineNumberNode(1, "p.jl")))
        state_of(ts)
        transferrable(ts)
        result = ItemResult(Int32(1), PASSED, ts, PerfStats())
        record_run(spec); record_done(spec, result)
        softscope_all!(Expr(:block, :(x = 1)))
        io = IOBuffer()
        write(io, encode_message(UInt64(1), KIND_RUN, spec))
        # A result's way back, which a worker's first item makes within its timeout.
        write(io, encode_message(UInt64(2), KIND_RESULT, result))
        write(io, encode_message(UInt64(3), KIND_ACTIVATE, ("", String["@"])))
        seekstart(io)
        try
            for _ in 1:3
                frame = read_message(io)
                frame === nothing || deserialize(IOBuffer(frame.payload))
            end
        catch
        end
    end
    # Starting a worker and talking to it: the workload cannot spawn a process.
    for (f, types) in PRECOMPILE_SIGNATURES
        precompile_or_throw(f, types)
    end
end

end # module RuntestsWorkers
