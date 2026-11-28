using Runtests.Private: prepare, execute, report, Monitor, MemStats, start_monitor!, stop_monitor!,
            set_phase!, PHASE_SETUP, PHASE_TEST, PHASE_REPORT,
            phase_stats, phase_peak, phase_seconds, MemStats, RunPhase,
            status_line, print_status_line,
            status_update!, print_memory_summary, fmt_bytes, print_bytes, print_1dp,
            print_int, nitems
using Base.ScopedValues: with
using Runtests.Private: printline, with_status_line_off
using Runtests.Private.Platform: process_rss, child_pids, process_tree, machine_memory,
                     platform_selfcheck!, ensure_checked!, PER_PROCESS_OK, cpu_ticks, process_cpu_seconds

# `n` MB of old garbage: it lived through collections, so only a full one frees it,
# and a run allocates too little to set one off. Made here rather than in the test
# body, whose frame could keep it reachable. The weak reference says whether it is
# still there.
@noinline function leave_old_garbage(n)
    kept = [fill(UInt8(1), 1_000_000) for _ in 1:n]
    GC.gc(false); GC.gc(false)
    return WeakRef(kept)
end

@testset "platform bindings" begin
    @testset "self-check" begin
        # Either the vendored accessors agree with an independent source, or they
        # are switched off. What must never happen is trusting a wrong one.
        ok = ensure_checked!()
        @test ok == PER_PROCESS_OK[]
        @test ok isa Bool
        # The Windows bindings pass their own check, the child listing included: no
        # other platform's run exercises them.
        Sys.iswindows() && @test ok
    end

    @testset "resident size agrees with Sys.maxrss" begin
        if PER_PROCESS_OK[]
            rss = process_rss(getpid())
            @test rss > 0
            @test rss < 100 * Sys.maxrss()
            @test rss > Sys.maxrss() ÷ 100
            @test process_rss(999999) <= 0          # a pid that is not ours
            # The bounds above only catch a binding that is wildly wrong; `ps`
            # reads the same figure through an interface of its own, in KiB.
            if !Sys.iswindows()
                ps = 1024 * parse(Int, strip(read(`ps -o rss= -p $(getpid())`, String)))
                @test isapprox(process_rss(getpid()), ps; rtol = 0.1)
            end
        end
    end

    @testset "CPU time: the machine's, and this process's with its reaped children's" begin
        busy, total, threads = cpu_ticks()
        @test threads == length(Sys.cpu_info())
        @test 0 < busy < total
        if Sys.iswindows()
            @test process_cpu_seconds() == -1.0
        else
            # Against `clock()`, which counts this process's CPU time its own way.
            spin(seconds) = (t = time(); x = 0.0; while time() - t < seconds; x += sin(x); end; x)
            clock() = ccall(:clock, Clong, ()) / 1e6
            a, c0 = process_cpu_seconds(), clock()
            spin(0.3)
            b, c1 = process_cpu_seconds(), clock()
            @test isapprox(b - a, c1 - c0; atol = 0.05)
            # A child's counts once it has exited and been waited for. Spin on the
            # child's own CPU clock rather than wall time so a loaded runner still
            # accumulates enough CPU time.
            run(`$(Base.julia_cmd()[1]) --startup-file=no -e "c0 = ccall(:clock, Clong, ()); t0 = time(); x = 0.0; while (ccall(:clock, Clong, ()) - c0) / 1e6 < 0.5 && time() - t0 < 30; global x += sin(x); end"`)
            @test process_cpu_seconds() - b >= 0.45
        end
    end

    @testset "children of this process are found" begin
        # On Windows whatever the self-check decided: the listing is the part of
        # the Windows bindings no other platform's run exercises.
        if PER_PROCESS_OK[] || Sys.iswindows()
            proc = run(`$(Base.julia_cmd()[1]) -e "sleep(30)"`; wait=false)
            try
                pid = Int32(Libc.getpid(proc))
                found = false
                for _ in 1:100
                    pid in child_pids(getpid()) && (found = true; break)
                    sleep(0.05)
                end
                @test found
                @test pid in process_tree([getpid()])
                @test getpid() in process_tree([getpid()])
            finally
                kill(proc, Base.SIGKILL)
                try wait(proc) catch end
            end
        end
    end

    @testset "a process tree is walked from its roots, however the children are listed" begin
        P = Runtests.Private.Platform
        # `pid => parent`, as a Windows snapshot lists them: 1 has a line of
        # descendants six deep, 8 is 1's other child, 20 and 21 name each other (a
        # parent's pid reused by its own child's child), 0 names itself, as the
        # System Idle Process does, and 30 is no one's.
        parents = Pair{Int32, Int32}[2 => 1, 3 => 2, 4 => 3, 5 => 4, 6 => 5, 7 => 6, 8 => 1,
                                     20 => 21, 21 => 20, 0 => 0, 30 => 99]
        children = P.children_in(parents)
        @test sort(children(1)) == [2, 8]
        @test children(0) == Int32[]
        @test children(42) == Int32[]
        # Four generations below a root and no further, each process once.
        @test sort(P.process_tree([1]; children)) == [1, 2, 3, 4, 5, 8]
        @test sort(P.process_tree([1]; maxdepth = 1, children)) == [1, 2, 8]
        @test sort(P.process_tree([20]; children)) == [20, 21]
        @test sort(P.process_tree([0]; children)) == [0]
        @test sort(P.process_tree([3, 30]; children)) == [3, 4, 5, 6, 7, 30]
    end

    @testset "the Windows structures have the layout Windows gives them" begin
        # The C layout rules for these fields are the same on every 64-bit
        # platform, so a field moved or resized fails here, and not only where
        # Windows would read the wrong bytes.
        offset(T, f) = fieldoffset(T, findfirst(==(f), fieldnames(T)))
        # Two `DWORD`s, then pointer-sized `SIZE_T`s: the same rule on every platform.
        M = Runtests.Private.Platform.ProcessMemoryCounters
        @test sizeof(M) == (Sys.WORD_SIZE == 64 ? 72 : 40)
        @test offset(M, :working_set) == (Sys.WORD_SIZE == 64 ? 16 : 12)
        if Sys.WORD_SIZE == 64
            E = Runtests.Private.Platform.ProcessEntry32W
            @test sizeof(E) == 568
            @test offset(E, :pid) == 8
            @test offset(E, :parent_pid) == 32
            @test offset(E, :exe_file) == 44
            B, J = RuntestsWorkers.JobBasicLimits, RuntestsWorkers.JobExtendedLimits
            @test sizeof(B) == 64
            @test offset(B, :limit_flags) == 16
            @test offset(B, :scheduling_class) == 60
            @test sizeof(J) == 144
            @test offset(J, :io) == 64
            @test offset(J, :peak_job_memory) == 136
        end
    end

    Sys.iswindows() && @testset "every process is listed with its parent" begin
        ps = Runtests.Private.Platform.process_parents_windows()
        @test any(p -> first(p) == getpid(), ps)
        proc = run(`$(Base.julia_cmd()[1]) -e "sleep(30)"`; wait=false)
        try
            child = Int32(Libc.getpid(proc))
            @test (child => Int32(getpid())) in Runtests.Private.Platform.process_parents_windows()
        finally
            kill(proc, Base.SIGKILL)
            try wait(proc) catch end
        end
    end

    @testset "machine memory is cgroup-aware and sane" begin
        used, total = machine_memory()
        @test total > 0
        @test 0 <= used <= total
        @test total == Int64(Sys.total_memory())   # already respects cgroup limits
    end

    if Sys.isapple()
        @testset "the machine's memory figure is the one the machine reports" begin
            # `vm_stat` reads the same counters through a different interface, so
            # it is an independent answer. What macOS itself calls memory in use is
            # what is wired, what the compressor holds, and what processes have
            # anonymous; the rest — free, purgeable, file cache — is available.
            function sample()
                pages = Dict{String, Int64}()
                for line in eachline(`vm_stat`)
                    m = match(r"^(.+?):\s+(\d+)\.$", line)
                    m === nothing || (pages[m.captures[1]] = parse(Int64, m.captures[2]))
                end
                in_use = (pages["Pages wired down"] + pages["Pages occupied by compressor"] +
                          pages["Anonymous pages"]) * Int64(ccall(:getpagesize, Cint, ()))
                used, total = machine_memory()
                return used / total, in_use / total
            end
            # Wide enough for the pages that belong to neither side of the split,
            # narrow enough to catch a figure that is answering a different question.
            # The two are read a moment apart while other processes come and go, and
            # on a 7G CI runner two workers exiting in between are more than the
            # margin, so a disagreement counts only if it holds on three tries.
            ours, theirs = sample()
            for _ in 2:3
                isapprox(ours, theirs; atol = 0.05) && break
                ours, theirs = sample()
            end
            @test isapprox(ours, theirs; atol = 0.05)
        end
    end

    @testset "byte formatting" begin
        @test fmt_bytes(0) == "-"
        @test endswith(fmt_bytes(5_000), "K")
        @test endswith(fmt_bytes(5_000_000), "M")
        @test endswith(fmt_bytes(5_000_000_000), "G")
    end
end

# Shared finished `Basic.jl` runs for testsets that inspect `Run` / `Monitor` state
# without needing a fresh worker boot of their own.
const _BASIC_W2 = Ref{Any}(nothing)
const _BASIC_W1 = Ref{Any}(nothing)
const _BASIC_W1_RS = Ref{String}("")

function shared_basic_w2()
    if _BASIC_W2[] === nothing
        p, target = prepare((fixture("Basic.jl"),); workers=2, logs=:issues, monitor=true, monitor_interval=1)
        run = execute(p, target)
        rm(run.scratch; force=true, recursive=true)
        _BASIC_W2[] = (p, run)
    end
    return _BASIC_W2[]
end

function shared_basic_w1()
    if _BASIC_W1[] === nothing
        rsdir = mktempdir()
        _BASIC_W1_RS[] = rsdir
        withenv("RUNTESTS_RUNSTATE_DIR" => rsdir) do
            p, target = prepare((fixture("Basic.jl"),); workers=1, logs=:issues, monitor=true)
            run = execute(p, target)
            rm(run.scratch; force=true, recursive=true)
            _BASIC_W1[] = (p, run)
        end
    end
    return _BASIC_W1[]
end

@testset "monitor" begin
    @testset "a run records its memory peaks" begin
        _, run = shared_basic_w2()
        @test run.monitor !== nothing
        st = run.monitor.stats
        @test st.machine_total > 0
        @test st.machine_peak_used > 0
        if PER_PROCESS_OK[]
            # the whole process tree, so more than this process alone
            @test st.peak_total_bytes >= st.peak_single_bytes > 0
            @test st.nprocs_peak >= 1
            @test phase_peak(st, PHASE_TEST) > 0
        end
        out = sprint(print_memory_summary, run.monitor)
        @test occursin("machine", out)
        if PER_PROCESS_OK[]
            @test occursin("testing", out)
            @test occursin("over-count", out)   # the caveat is stated, not hidden
        end
        @test occursin(Sys.iswindows() ? r"cpu · \d+% of \d+ threads for the whole machine \(average over the run\)\n" :
                       r"cpu · \d+% of \d+ threads for this run's processes, \d+% for the whole machine \(averages over the run\)\n", out)
    end

    @testset "how busy the run kept the CPUs, and the machine" begin
        R, F = Runtests.Private.CpuReading, Runtests.Private.FIELD
        line(a, b) = sprint(io -> Runtests.Private.print_cpu(io, a, b))
        # Ten seconds on four threads: the machine busy for 30 of the 40
        # thread-seconds, the run's processes for 12 of them.
        a = R(1_000, 10_000, 4, 5.0, 100.0)
        @test line(a, R(31_000, 50_000, 4, 17.0, 110.0)) ==
              "  cpu$(F)30% of 4 threads for this run's processes, 75% for the whole machine (averages over the run)\n"
        # Without a total for the run's processes, the machine alone.
        machine_only = "  cpu$(F)75% of 4 threads for the whole machine (average over the run)\n"
        @test line(R(1_000, 10_000, 4, -1.0, 100.0), R(31_000, 50_000, 4, -1.0, 110.0)) == machine_only
        # A run that used more than the machine could give is a reading gone wrong.
        @test line(a, R(31_000, 50_000, 4, 55.0, 110.0)) == machine_only
        # Without an end reading there is nothing to say.
        @test line(a, R()) == ""
    end

    @testset "no stage claims more than the run as a whole" begin
        _, run = shared_basic_w1()
        st = run.monitor.stats
        # The run-wide peak is still the largest of the stages, and each stage's
        # largest single process is within its own total.
        for phase in instances(RunPhase)
            ps = phase_stats(st, phase)
            @test ps.peak_total <= st.peak_total_bytes
            @test ps.peak_single <= max(ps.peak_total, 0)
        end
        @test st.peak_total_bytes ==
            maximum(ps -> ps.peak_total, st.phases)
    end

    @testset "off a terminal, a report every ten finished items, none within five seconds of the last" begin
        due = Runtests.Private.progress_due
        @test !due(9, 0, 100.0, 0.0)
        @test due(10, 0, 100.0, 0.0)
        @test !due(10, 0, 104.9, 100.0)
        @test due(10, 0, 105.0, 100.0)
        # Counted from the last report, whatever made it.
        @test due(57, 47, 200.0, 190.0)
        @test !due(56, 47, 200.0, 190.0)

        # Drive `maybe_print` directly on a 12-item run off a terminal with a 1-hour clock:
        # immune to host CPU/memory threshold crossings during real sleeps, while still
        # exercising `maybe_print` -> `progress_due` -> `status_line` -> `done_reported`.
        items = join(("@testitem \"item $(lpad(k, 2, '0'))\" begin\n    @test true\nend\n" for k in 1:12), "\n")
        dir = make_pkg("ProgressLines", "test/a_test.jl" => items)
        p, target = prepare((dir,); workers = 0, logs = :issues, monitor = false)
        run = execute(p, target)
        rm(run.scratch; force = true, recursive = true)
        P = Runtests.Private
        _, out = with(P.TTY_OVERRIDE => false) do
            capture_run() do
                m = Monitor(run; print_interval = 3600.0)
                P.set_phase!(m, P.PHASE_TEST)
                m.last_phase_printed = P.PHASE_TEST
                m.last_sample = P.Sample(6.0f0, P.PHASE_TEST, Int16(1), Int16(0), Int64(100), Int64(100), Int32(1),
                                         Int64(50), Int64(100), 0.1f0, -1.0f0)
                now = time()
                @atomic run.ndone = 10
                m.done_reported = 0
                # Within the 5s gap: suppressed even at 10 finished items.
                m.last_print = now - 2.0
                P.maybe_print(m)
                @test m.done_reported == 0
                # Past the 5s gap: emits the 10/12 progress line and advances `done_reported`.
                m.last_print = now - 6.0
                P.maybe_print(m)
                @test m.done_reported == 10
                # Fewer than 10 more items finished: stays quiet even past the 5s gap.
                @atomic run.ndone = 12
                m.last_print = time() - 6.0
                P.maybe_print(m)
                @test m.done_reported == 10
            end
        end
        counts = [parse(Int, m[1]) for m in eachmatch(r"· INFO · +(\d+)/12", out)]
        @test counts == [10]
    end

    @testset "an item's memory is its worker's with what the worker started, over the attempt" begin
        dir = make_pkg("TreeMemory", "test/t_test.jl" => """
            @testitem "starts a big process" begin
                run(`\$(Base.julia_cmd()) --startup-file=no -e 'x = ones(UInt8, 350_000_000); sleep(1.2); print(sum(x) > 0)'`)
                @test true
            end
            """)
        with_runstate_dir() do _
            (states, run, _), out = capture_run(() -> run_states(dir; workers = 1, logs = :issues, monitor = true))
            @test states["starts a big process"] === Runtests.Private.PASSED
            if Runtests.Private.Platform.PER_PROCESS_OK[]
                done = match(r"DONE .* worker max +([0-9.]+)G", out)
                @test done !== nothing && parse(Float64, done[1]) >= 0.35
                rs = Runtests.Private.read_run_state(run.runstate.path)
                @test only(rs.statuses).peak_rss_mb >= 350
                # `worker max` in the summary and monitor stats is the worker subtree peak
                # (worker + spawned child), matching `worker max` on the `DONE` line.
                @test run.monitor.stats.peak_worker_bytes >= 350_000_000
                @test round(run.monitor.stats.peak_worker_bytes / 1.0e9; digits = 1) >= parse(Float64, done[1])
                summary = sprint(io -> print_memory_summary(io, run.monitor))
                @test occursin(
                    "worker max " * sprint(io -> print_bytes(io, run.monitor.stats.peak_worker_bytes, Runtests.Private.BYTES_WIDTH)),
                    summary,
                )
            end
        end
    end

    @testset "the status line says what is happening" begin
        _, run = shared_basic_w1()
        line = status_line(run.monitor)
        @test startswith(line, Runtests.Private.MARK_INFO * " w0" * Runtests.Private.FIELD)
        @test occursin("INFO", line)
        @test occursin("/", line)             # done/total
        @test occursin("failed", line)
        @test occursin("workers", line)
        @test occursin("mem ", line)

        # Each memory field says which number it is, and is that number. `w0` was
        # none of the three: it labelled the whole tree summed with the name of one
        # process in it, and `worker max` is the peak of any single worker subtree.
        m = run.monitor
        s = m.last_sample
        if Runtests.Private.Platform.PER_PROCESS_OK[] && s.total_rss > 0
            @test occursin(
                "tree mem " * sprint(io -> print_bytes(io, s.total_rss, Runtests.Private.TOTAL_WIDTH)), line
            )
            @test occursin(
                "(max " * sprint(io -> print_bytes(io, m.stats.peak_total_bytes)) * ")",
                line
            )
            if m.stats.peak_worker_bytes > 0
                @test occursin(
                    "worker max " * sprint(io -> print_bytes(io, m.stats.peak_worker_bytes, Runtests.Private.TOTAL_WIDTH)),
                    line
                )
            end
            # A sum is at least its largest term, so the same holds of the peaks,
            # and a peak is at least the reading it was taken from.
            @test s.total_rss >= s.largest_rss
            @test m.stats.peak_total_bytes >= m.stats.peak_single_bytes
            @test m.stats.peak_total_bytes >= m.stats.peak_worker_bytes
            @test m.stats.peak_total_bytes >= s.total_rss
        end
        @test count("w0", line) == 1        # the speaker, not a field label

        # Without a load average, as on Windows, the line gives the machine's CPU use
        # in percent, once a window of it has passed.
        saved = m.reading
        r = saved.sample
        sample = Runtests.Private.Sample(r.t, r.phase, r.nprocs, r.nworkers, r.total_rss, r.largest_rss, r.largest_pid,
                                         r.machine_used, r.machine_total, -1.0f0, 73.4f0)
        @atomic m.reading = Runtests.Private.Reading(sample, saved.peak_total, saved.peak_single, saved.peak_worker,
                                                     saved.phase_entered, saved.worker_peak, saved.worker_pid,
                                                     saved.tree_rss, saved.attempt_peak, saved.attempt_key)
        @test occursin(" · cpu  73% · ", status_line(m))
        @test !occursin(r"cpu +\d+\.\d/", status_line(m))
        @atomic m.reading = saved
        # A window has to pass before there is a percentage, and one starts with the first.
        saved_at, saved_pct = m.cpu_window_at, m.cpu_pct
        try
            m.cpu_window_at = 0.0
            @test Runtests.Private.cpu_percent!(m, 100.0) < 0
            @test Runtests.Private.cpu_percent!(m, 105.0) < 0
            pct = Runtests.Private.cpu_percent!(m, 100.0 + Runtests.Private.CPU_WINDOW_S)
            @test pct == -1 || 0 <= pct <= 100
        finally
            m.cpu_window_at, m.cpu_pct = saved_at, saved_pct
        end

        # It is redrawn after every line the run prints, so it must not allocate to
        # do it: this is the one place in the run where formatting is on the hot path.
        # The steady-state cost. The clock is reformatted when the second turns,
        # which is one allocation a second however often the line is drawn, so the
        # measurement is over several draws.
        buf = IOBuffer()
        print_status_line(buf, run.monitor)
        draws = map(1:8) do _
            truncate(buf, 0)
            @allocated print_status_line(buf, run.monitor)
        end
        @test minimum(draws) == 0
    end

    @testset "the status line names the item that has been running longest" begin
        p, run = shared_basic_w2()
        m = run.monitor
        @test length(run.slots) == 2
        named(i) = " · " * sprint(io -> Runtests.Private.print_clipped(io, p.items.name[i], Runtests.Private.RUNNING_WIDTH))
        ItemIdx = Runtests.Private.ItemIdx
        saved_starts = (run.statuses.start[1], run.statuses.start[2])
        try
            # The second slot's item started first, so it is named, whichever slot
            # comes first.
            @atomic run.slots[1].current = ItemIdx(1)
            @atomic run.slots[2].current = ItemIdx(2)
            run.statuses.start[1], run.statuses.start[2] = 5f0, 2f0
            @test endswith(status_line(m), named(2))
            run.statuses.start[1], run.statuses.start[2] = 2f0, 5f0
            @test endswith(status_line(m), named(1))
            # A slot between items holds nothing to name.
            @atomic run.slots[1].current = ItemIdx(0)
            @test endswith(status_line(m), named(2))
            @atomic run.slots[2].current = ItemIdx(0)
            @test !occursin(p.items.name[2], status_line(m))

            # Wide terminals let the trailing item name expand past `RUNNING_WIDTH`.
            long_name = "a_very_long_test_item_name_exceeding_twenty_eight_chars_easily"
            saved_name = p.items.name[1]
            saved_cols = m.columns
            try
                p.items.name[1] = long_name
                @atomic run.slots[1].current = ItemIdx(1)
                m.columns = 0
                off_tty = status_line(m)
                @test occursin("…", off_tty) && !occursin(long_name, off_tty)
                m.columns = 220
                wide = status_line(m)
                @test occursin(long_name, wide)
            finally
                p.items.name[1] = saved_name
                m.columns = saved_cols
            end
        finally
            foreach(sl -> (@atomic sl.current = ItemIdx(0)), run.slots)
            run.statuses.start[1], run.statuses.start[2] = saved_starts
        end
    end

    @testset "a printed line and the status line are one update" begin
        _, run = shared_basic_w1()
        m = run.monitor
        out = String(take!(copy(status_update!(m, "a line of output"))))
        # Erase, the line, then the status line again — assembled whole, because
        # three separate writes are what makes a busy run flicker.
        @test startswith(out, "\r\e[2K" * "a line of output" * "\n")
        @test occursin("\r\e[2K" * Runtests.Private.MARK_INFO, out)
        # The status line gives the time to the second, which can tick between the
        # update and the line it is compared with here.
        untimed(s) = replace(s, r"\d\d:\d\d:\d\d" => "hh:mm:ss")
        @test endswith(untimed(out), untimed(status_line(m)))
        # A line that already ends in a newline does not get a second one.
        out2 = String(take!(copy(status_update!(m, "ends in a newline\n"))))
        @test occursin("ends in a newline\n\r\e[2K" * Runtests.Private.MARK_INFO, out2)
        @test !occursin("\n\n", out2)
    end

    @testset "numbers are written without formatting a string first" begin
        for n in (0, 7, 99, 1234, -42)
            @test sprint(io -> print_int(io, n)) == string(n)
            @test sprint(io -> print_int(io, n, 8)) == lpad(string(n), 8)
        end
        for b in (0, 1, 5_000, 1_000_000, 5_000_000, 1_000_000_000, 3_500_000_000, 123_000_000_000)
            plain = fmt_bytes(b)
            @test sprint(io -> print_bytes(io, b)) == plain
            # The padding is computed from the digits it is about to write, so the
            # two can never disagree about the width.
            @test sprint(io -> print_bytes(io, b, 7)) == lpad(plain, 7)
        end

        # No figure is ever four digits wide: a column that is three digits except
        # occasionally four is a column that moves.
        for b in vcat(
                [k * 1_000 for k in (1, 500, 999, 1000)],
                [999_499, 999_500],
                [k * 1_000_000 for k in (1, 500, 999, 1000)],
                [999_499_999, 999_500_000],
                [k * 1_000_000_000 for k in (1, 9, 12, 99)],
                [7_500_000_000, 64_250_000_000],
            )
            text = fmt_bytes(b)
            @test !occursin(r"[0-9]{4}", text)
            @test last(text) in ('K', 'M', 'G')
        end
        @test fmt_bytes(999_499) == "999K"
        @test fmt_bytes(999_500) == "1M"            # not "1000K"
        @test fmt_bytes(999_499_999) == "999M"
        @test fmt_bytes(999_500_000) == "1.0G"      # not "1000M"
        # Base-10 throughout: 10^9 bytes to the G.
        @test fmt_bytes(1_000_000_000) == "1.0G"
        @test fmt_bytes(2_000_000_000) == "2.0G"
        for x in (0.0, 1.0, 2.75, 17.25, -3.5)
            @test parse(Float64, sprint(io -> print_1dp(io, x))) == round(10x) / 10
            @test length(sprint(io -> print_1dp(io, x, 7))) == 7
        end
        # None of them builds a string on the way: the status line writes three of
        # these on every line a run prints.
        io = IOBuffer()
        gb() = print_bytes(io, 3.5e9, 5)
        dec() = print_1dp(io, 2.75, 5)
        int() = print_int(io, 1234, 6)
        for f in (gb, dec, int)
            f()
            truncate(io, 0)
            @test @allocated(f()) == 0
            truncate(io, 0)
        end
    end

    @testset "monitor=false runs without one" begin
        p, target = prepare((fixture("Basic.jl"),); workers=1, logs=:issues, monitor=false)
        run = execute(p, target)
        rm(run.scratch; force=true, recursive=true)
        @test run.monitor === nothing
        @test all(==(Runtests.Private.PASSED), run.statuses.state)
        @test stop_monitor!(nothing) === nothing     # stopping a monitor there isn't is fine
    end

    @testset "a report fires on a clock, on a phase change, and near OOM" begin
        _, run = shared_basic_w1()
        m = Monitor(run)

        # Upward through a mark is worth saying; sitting above it is not, and
        # neither is drifting back down.
        @test Runtests.Private.crossed_memory_mark!(m, 50.0, 1000.0) == 0
        @test Runtests.Private.crossed_memory_mark!(m, 91.0, 1000.0) == 90
        @test Runtests.Private.crossed_memory_mark!(m, 93.0, 1000.0) == 0     # still between marks
        @test Runtests.Private.crossed_memory_mark!(m, 97.5, 1000.0) == 97    # the highest of 95, 96, 97
        @test Runtests.Private.crossed_memory_mark!(m, 99.5, 1000.0) == 99
        @test Runtests.Private.crossed_memory_mark!(m, 80.0, 1000.0) == 0

        # Crossing the same mark again says nothing until it has been quiet a
        # while, so a machine breathing across a boundary does not narrate.
        @test Runtests.Private.crossed_memory_mark!(m, 96.5, 1010.0) == 0
        @test Runtests.Private.crossed_memory_mark!(m, 80.0, 1010.0) == 0
        @test Runtests.Private.crossed_memory_mark!(m, 96.5, 1000.0 + Runtests.Private.MEMORY_MARK_QUIET + 1) == 96

        # Every mark the run is told to watch is one it can report.
        @test Runtests.Private.MEMORY_MARKS == (90, 95, 96, 97, 98, 99)
        @test length(m.mark_said) == length(Runtests.Private.MEMORY_MARKS)
    end

    @testset "the memory guard holds work back, then collects, then restarts, then lets go" begin
        # Fed readings rather than a machine short of memory: what it does depends
        # only on what the readings say and for how long they have said it.
        p, target = prepare((fixture("Basic.jl"),); workers=0, logs=:issues, monitor=false)
        run = execute(p, target)
        rm(run.scratch; force=true, recursive=true)
        m = Monitor(run)
        limit = p.cfg.memory_threshold
        function reading(pressure)
            m.last_sample = Runtests.Private.Sample(
                1.0f0, PHASE_TEST, Int16(1), Int16(0), 0, 0, Int32(0),
                round(Int64, pressure * 2^30), Int64(2^30), 0.0f0, -1.0f0
            )
        end
        reading(limit / 2)
        Runtests.Private.guard!(m)
        @test !Runtests.Private.is_paused(run.queues)
        reading(min(1.0, limit + 0.02))
        release = round(Int, 100 * (limit - Runtests.Private.GUARD_HYSTERESIS))
        collections = Base.gc_num().pause
        @test_logs (:warn, Regex("holding off on new test items until it is below $release%")) Runtests.Private.guard!(m)
        @test Runtests.Private.is_paused(run.queues)
        # Collecting costs less than waiting, so the hold starts with it.
        @test Base.gc_num().pause > collections
        # Dipping under the threshold is not enough to let go: a machine hovering on
        # it would take and release the hold at every sample.
        reading(limit - Runtests.Private.GUARD_HYSTERESIS / 2)
        @test_logs Runtests.Private.guard!(m)
        @test Runtests.Private.is_paused(run.queues)
        @test m.stats.guard_actions == 1
        reading(min(1.0, limit + 0.02))
        # Still over once holding back has had its chance: collect.
        m.over_since = time() - Runtests.Private.GUARD_BACKPRESSURE_SECONDS - 1
        Runtests.Private.guard!(m)
        @test m.stats.guard_actions == 2
        # Still over after that: restart a worker, and not again within the minute.
        m.over_since = time() - Runtests.Private.GUARD_GC_SECONDS - 1
        Runtests.Private.guard!(m)
        @test m.stats.guard_actions == 3
        Runtests.Private.guard!(m)
        @test m.stats.guard_actions == 3
        # Well below it, the hold ends, and the run says so.
        reading(limit / 2)
        _, out = capture_run(() -> Runtests.Private.guard!(m))
        @test !Runtests.Private.is_paused(run.queues)
        @test occursin("memory is down to $(round(Int, 50 * limit))%; no longer holding off on new test items", out)
    end

    @testset "a worker held back for memory collects its garbage first" begin
        # Between units it is idle, and what its items left behind is what the hold
        # waits to see go; a worker left alone may not collect it for a long time.
        p, _ = prepare((fixture("Basic.jl"),); workers=1, logs=:issues, monitor=false, announce=false)
        q = Runtests.Private.Queues(p)
        file = joinpath(mktempdir(), "collections")
        w = RuntestsWorkers.Worker(; threads = "1", redirect_io = IOBuffer())
        try
            # How many collections the worker has made, written where this process can read it.
            function collections()
                RuntestsWorkers.remote_fetch(w, :(write($file, string(Base.gc_num().pause))))
                return parse(Int, read(file, String))
            end
            before = collections()
            slot = Runtests.Private.Slot(Runtests.Private.SlotIdx(1), Runtests.Private.ProfileIdx(1), w, 0.0, 0,
                                         Runtests.Private.ItemIdx(0), Int8(0), "", String[], false,
                                         Runtests.Private.ItemIdx(0))
            Runtests.Private.set_paused!(q, true)
            released = @async (sleep(0.05); Runtests.Private.set_paused!(q, false))
            Runtests.Private.wait_while_paused(q, slot)
            wait(released)
            @test collections() > before
        finally
            close(w)
        end
    end

    @testset "the memory guard restarts a worker between items, and stops no item" begin
        # Asked while the worker is running an item: the item finishes and passes,
        # and the next one gets a fresh process.
        marks = mktempdir()
        ready = joinpath(marks, "ready")
        release = joinpath(marks, "release")
        dir = make_pkg("GuardRecycle",
            "test/t_test.jl" => """
            @testitem "holds the worker" begin
                touch($(repr(ready)))
                deadline = time() + 60
                while !isfile($(repr(release))) && time() < deadline
                    sleep(0.02)
                end
                @test true
            end
            @testitem "runs after" begin
                @test true
            end
            """,
            "test/TestItems.toml" => "[order]\nfirst = [\"holds the worker\"]\n",
        )
        (states, run, p), out = capture_run() do
            task = @async run_states(dir; workers=1, logs=:issues, monitor=false)
            deadline = time() + 300
            while !isfile(ready) && !istaskdone(task) && time() < deadline
                sleep(0.05)
            end
            try
                Runtests.Private.recycle_biggest_worker!(Monitor(Runtests.Private.LIVE_RUN.run))
            finally
                touch(release)
            end
            fetch(task)
        end
        @test states["holds the worker"] === Runtests.Private.PASSED
        @test states["runs after"] === Runtests.Private.PASSED
        pid(name) = run.statuses.pid[findfirst(==(name), p.items.name)]
        @test pid("holds the worker") != pid("runs after")
        @test occursin("restarting w1 (pid $(pid("holds the worker"))", out)
        @test occursin("once its item is done", out)
        @test occursin(Regex("EXIT · pid $(pid("holds the worker")) · 1 item · .* · restarted by the memory guard"), out)
    end

    @testset "a run with workers frees what the session left behind while they start" begin
        shared_basic_w1()   # Basic.jl compiled and its test environment cached
        garbage = leave_old_garbage(256)
        # Asked by whether the garbage is gone, not by the bytes left: a process on a
        # machine short of memory collects in full on its own, before the run as much
        # as during it, and the count of live bytes says more about that than the run.
        if garbage.value === nothing
            @test_skip "the process collected the garbage itself, before the run"
        else
            capture_run(() -> run_states(fixture("Basic.jl"); workers=1, logs=:issues, monitor=false))
            @test garbage.value === nothing
        end
    end

    @testset "a run with no workers does not talk about workers" begin
        (_, run, _), out = capture_run() do
            run_states(fixture("Basic.jl"); workers=0, logs=:issues, monitor=true,
                       monitor_interval=1)
        end
        item_lines = filter(l -> occursin("· START", l) || occursin("· DONE", l),
                            collect(eachsplit(out, '\n')))
        @test !isempty(item_lines)
        # The glyph is still there — it is how a line is read at a glance — but
        # there is no worker to number.
        @test all(item_lines) do l
            any(m -> startswith(l, m * " "), (Runtests.Private.MARK_RUNNING, Runtests.Private.MARK_PASSED, Runtests.Private.MARK_FAILED, Runtests.Private.MARK_SET_ASIDE, Runtests.Private.MARK_ITEM, Runtests.Private.MARK_WORKER))
        end
        @test !any(l -> occursin(r" w\d+ · ", l), item_lines)

        # Asked for directly rather than waited for: whether a periodic report
        # lands inside a two-second run depends on how busy the machine is, and
        # what is being checked here is the shape of one, not its timing.
        info = status_line(run.monitor)
        @test startswith(info, Runtests.Private.MARK_INFO * " ")
        @test !occursin("w0", info)
        @test !occursin("workers", info)
        # One process, so one memory figure and its peak, not three names for it.
        @test occursin("rss ", info)
        @test occursin("max ", info)
        @test !occursin("tree", info)
        @test !occursin("child", info)

        # ...and the same in the summary.
        summary = sprint(io -> print_memory_summary(io, run.monitor))
        @test occursin("testing", summary)
        @test !occursin("across all Runtests processes", summary)
        @test !occursin("largest single process", summary)
    end

    @testset "a count is pluralised correctly even when adding an s would not" begin
        @test Runtests.Private.plural(1, "worker") == "1 worker"
        @test Runtests.Private.plural(2, "worker") == "2 workers"
        @test Runtests.Private.plural(1, "process", "processes") == "1 process"
        @test Runtests.Private.plural(2, "process", "processes") == "2 processes"
    end

    @testset "a dead worker's memory is its own" begin
        _, run = shared_basic_w1()
        m = Monitor(run)
        r = @atomic m.reading
        @atomic m.reading = Runtests.Private.Reading(r.sample, r.peak_total, r.peak_single, r.peak_worker, r.phase_entered,
                                                 [Int64(3_000_000_000)], Int32[4242], [Int64(0)], [Int64(0)], [Int64(0)])
        note(pid) = Runtests.Private.memory_note(m, 1, pid)
        @test occursin("peak rss $(fmt_bytes(Int64(3_000_000_000)))", note(4242))
        # A worker that died before a sample saw it is not given the peak of the
        # one before it in the slot.
        @test !occursin("peak rss", note(4243))
    end

    @testset "a stage lasts until the next one starts" begin
        st = MemStats()
        # Nothing entered: nothing to report, and no negative durations.
        for phase in instances(RunPhase)
            @test phase_seconds(st, phase, 100.0) == 0.0
            @test phase_peak(st, phase) == 0
        end
        @atomic phase_stats(st, PHASE_SETUP).entered = 10.0
        @atomic phase_stats(st, PHASE_TEST).entered = 20.0
        @test phase_seconds(st, PHASE_SETUP, 100.0) == 10.0
        # The last stage entered runs until the run ends.
        @test phase_seconds(st, PHASE_TEST, 100.0) == 80.0
        # One never entered stays at nothing even with others around it.
        @test phase_seconds(st, PHASE_REPORT, 100.0) == 0.0
        # A finish before the stage began is a duration of zero, not a negative.
        @test phase_seconds(st, PHASE_TEST, 5.0) == 0.0
    end

    @testset "a sample counts against the stage it was taken in" begin
        _, run = shared_basic_w1()
        m = Monitor(run)
        st = m.stats
        for ps in st.phases
            ps.peak_total = 0; ps.peak_single = 0; ps.peak_worker = 0; ps.nprocs_at_peak = 0; ps.starts = 0
        end
        sample(phase, total, largest, n, workers = 0) =
            Runtests.Private.Sample(1.0f0, phase, Int16(n), Int16(workers), Int64(total), Int64(largest),
                        Int32(1), Int64(0), Int64(0), 1.0f0, -1.0f0)
        Runtests.Private.update_stats!(m, sample(PHASE_SETUP, 800, 500, 2), Int64(300))
        Runtests.Private.update_stats!(m, sample(PHASE_TEST, 3000, 700, 9, 8), Int64(1100))
        Runtests.Private.update_stats!(m, sample(PHASE_TEST, 2000, 900, 5, 4), Int64(1400))
        @test phase_peak(st, PHASE_SETUP) == 800
        @test phase_stats(st, PHASE_SETUP).peak_worker == 300
        @test phase_peak(st, PHASE_TEST) == 3000        # the larger of the two
        @test phase_stats(st, PHASE_TEST).peak_single == 900
        @test phase_stats(st, PHASE_TEST).peak_worker == 1400
        @test st.peak_worker_bytes == 1400
        # The count belongs to the sample that set the peak, so that the two read
        # together. A later sample with more processes and a smaller total is a
        # different moment and does not contribute its count to this one.
        @test phase_stats(st, PHASE_TEST).nprocs_at_peak == 9
        @test phase_stats(st, PHASE_TEST).workers_at_peak == 8
        Runtests.Private.update_stats!(m, sample(PHASE_TEST, 2500, 400, 40, 8))
        @test phase_stats(st, PHASE_TEST).nprocs_at_peak == 9
        # ...and a larger total brings its own counts with it.
        Runtests.Private.update_stats!(m, sample(PHASE_TEST, 4000, 400, 3, 2))
        @test phase_stats(st, PHASE_TEST).nprocs_at_peak == 3
        @test phase_stats(st, PHASE_TEST).workers_at_peak == 2
        # A stage that saw no sample keeps nothing from the others.
        @test phase_peak(st, PHASE_REPORT) == 0
    end

    @testset "a stage's processes are the coordinator, its workers and what they spawned" begin
        text(n, workers) = Runtests.Private.procs_text(Runtests.Private.PhaseStats(; nprocs_at_peak = n, workers_at_peak = workers))
        @test text(12, 8) == "coordinator + 8 workers + 3 spawned"
        @test text(9, 8) == "coordinator + 8 workers"
        @test text(2, 1) == "coordinator + 1 worker"
        # Setup has no workers; what it spawns is the precompiling.
        @test text(1, 0) == "coordinator"
        @test text(2, 0) == "coordinator + 1 spawned"
    end

    @testset "the summary reports each stage the run went through" begin
        # Each item holds memory while both run, so that the testing stage peaks while
        # the workers are alive. A two-file barrier guarantees both workers hold their
        # resident buffer at the same time even if one boots slower than the other.
        barrier = mktempdir()
        dir = make_pkg("StagePeaks", "test/t_test.jl" => join((
            """
            @testitem "holds memory $i" begin
                x = fill(UInt8(1), 350_000_000)   # written, so resident
                touch($(repr(joinpath(barrier, "ready_$i"))))
                deadline = time() + 60
                while !isfile($(repr(joinpath(barrier, "ready_$(3 - i)")))) && time() < deadline
                    sleep(0.05)
                end
                sleep(0.8)
                @test sum(view(x, 1:1000)) == 1000
            end
            """ for i in 1:2), "\n"))
        p, target = prepare((dir,); workers=2, logs=:issues, monitor=true)
        run = execute(p, target)
        rm(run.scratch; force=true, recursive=true)
        st = run.monitor.stats
        summary = sprint(io -> print_memory_summary(io, run.monitor))

        # Every stage the run entered is stamped, and the ones it went through
        # have a line of their own.
        @test phase_stats(st, PHASE_SETUP).entered > 0
        @test phase_stats(st, PHASE_TEST).entered >
            phase_stats(st, PHASE_SETUP).entered
        @test occursin("setup", summary)
        @test occursin("testing", summary)
        @test occursin("tree max", summary)
        @test occursin("worker max", summary)
        @test occursin("% compile", summary)
        # Both items hold memory during testing, so it is the expensive stage; pre-spawned
        # workers may already be booting alongside precompilation during setup, so setup can
        # briefly hold more processes, while testing still counts coordinator + 2 workers.
        @test phase_peak(st, PHASE_TEST) >= phase_peak(st, PHASE_SETUP)
        @test phase_stats(st, PHASE_TEST).nprocs_at_peak >= 3
        @test phase_stats(st, PHASE_TEST).workers_at_peak == 2
        # The workers are counted as workers, in the stage that ran them.
        testing = only(filter(l -> occursin("testing", l), collect(eachsplit(summary, '\n'))))
        @test occursin("coordinator + 2 workers", testing)
        @test !occursin(r"over \d+ process", summary)

        # No single run-wide peak leads the summary: the stages say it.
        @test !occursin("largest single process", summary)
        @test !occursin("across all Runtests processes", summary)
        @test !occursin("by phase", summary)
        # The caveat about shared pages survives, once.
        @test count("over-count", summary) == 1
        @test occursin("machine", summary)

        # Only the stage that runs items can have a compile share.
        compile_lines = filter(l -> occursin("% compile", l), collect(eachsplit(summary, '\n')))
        @test length(compile_lines) == 1
        @test occursin("testing", only(compile_lines))
    end

    @testset "replacing workers is reported, reusing them is not" begin
        # Peak concurrency cannot show process churn: a sandbox worker replaces a
        # pool worker in the same slot, so a run that starts a process per item
        # never has more alive at once than one that starts none.
        dir = make_pkg("ChurnSummary", "test/t_test.jl" => string(
            ("""
            @testitem "solo $i" sandbox=true begin
                @test true
            end
            """ for i in 1:2)...
        ))
        p, target = prepare((dir,); workers=1, logs=:issues, monitor=true)
        run = execute(p, target)
        rm(run.scratch; force=true, recursive=true)
        st = run.monitor.stats
        @test phase_stats(st, PHASE_TEST).starts == 2
        # One worker at a time. The whole tree can hold more, such as a process that
        # a worker starts, which this run does not decide.
        @test phase_stats(st, PHASE_TEST).workers_at_peak <= 1
        summary = sprint(io -> print_memory_summary(io, run.monitor))
        @test occursin("2 worker starts", summary)

        # A suite that reuses its worker says nothing about starts: that number
        # would be the worker count again, under another name.
        _, run2 = shared_basic_w1()
        @test phase_stats(run2.monitor.stats, PHASE_TEST).starts == 1
        @test !occursin("worker start", sprint(io -> print_memory_summary(io, run2.monitor)))
    end

    @testset "a run with no workers reports stages without process counts" begin
        p, target = prepare((fixture("Basic.jl"),); workers=0, logs=:issues, monitor=true)
        run = execute(p, target)
        rm(run.scratch; force=true, recursive=true)
        # A sample of its own: a short run on a busy machine can finish between
        # two of the monitor's, and what is under test here is the shape of the
        # line, not whether one happened to land.
        Runtests.Private.update_stats!(run.monitor,
            Runtests.Private.Sample(1.0f0, PHASE_TEST, Int16(1), Int16(0), Int64(500_000_000), Int64(500_000_000),
                        Int32(getpid()), Int64(0), Int64(0), 1.0f0, -1.0f0))
        summary = sprint(io -> print_memory_summary(io, run.monitor))
        @test occursin("testing", summary)
        @test occursin("rss ", summary)
        # One process, so nothing to total and nothing to compare against.
        @test !occursin("tree max", summary)
        @test !occursin("worker max", summary)
        @test !occursin(r"\d+ process", summary)
        @test !occursin("coordinator", summary)
        @test !occursin("over-count", summary)
    end

    @testset "precompiling a setup is measured as its own stage" begin
        # A module nothing has compiled before, so the stage actually runs and
        # spawns the process that does the compiling. Its top level runs while it
        # compiles, and the pause there keeps that process alive for several of the
        # monitor's samples: compiling it alone can take less than one interval.
        dir = make_pkg("ColdStage")
        setup = string("Cold", string(hash(dir); base=16))
        mkpath(joinpath(dir, "test", "testsetups"))
        write(joinpath(dir, "test", "testsetups", setup * ".jl"),
              "module $setup
" * join(["f$i(x) = x + $i" for i in 1:200], "
") * "
sleep(1.5)
end
")
        write(joinpath(dir, "test", "a_test.jl"), """
        @testitem "uses it" begin
            using $setup
            @test $setup.f1(1) == 2
        end
        """)
        p, target = prepare((dir,); workers=1, logs=:issues, monitor=true)
        run = execute(p, target)
        rm(run.scratch; force=true, recursive=true)
        st = run.monitor.stats
        # The process doing the compiling is in the tree and counted there, in
        # the setup stage that spawned it: some sample of that stage has it, though
        # not necessarily the one that set the stage's peak, which can come after it
        # has gone. Windows lists no child processes.
        Sys.iswindows() || @test Runtests.Private.phase_stats(st, PHASE_SETUP).nprocs_peak >= 2
        @test phase_peak(st, PHASE_SETUP) > 0
        summary = sprint(io -> print_memory_summary(io, run.monitor))
        @test occursin("setup", summary)
    end

    @testset "the memory summary reports totals, not what was running" begin
        _, run = shared_basic_w1()
        summary = sprint(io -> print_memory_summary(io, run.monitor))
        @test occursin("testing", summary)
        @test occursin("tree max", summary)
        # What was running at the peak was never the useful part; which stage the
        # peak fell in is, and each stage has its own line now.
        @test !occursin("running ", summary)
    end

    @testset "the run state records the memory summary" begin
        p, _ = shared_basic_w1()
        withenv("RUNTESTS_RUNSTATE_DIR" => _BASIC_W1_RS[]) do
            @test !isempty(Runtests.Private.runstate_files(p.root))
            @test Runtests.Private.read_run_state(last(Runtests.Private.runstate_files(p.root))) !== nothing
        end
    end
end

@testset "the status line and a second writer" begin
    @testset "withdrawing the line is restored even when the body throws" begin
        p, target = prepare((fixture("Basic.jl"),); workers=0, logs=:issues, monitor=true)
        run = execute(p, target)
        rm(run.scratch; force=true, recursive=true)
        m = run.monitor
        @test Runtests.Private.with_status_line_off(m) do
            m.quiet
        end
        @test !m.quiet
        @test_throws ErrorException Runtests.Private.with_status_line_off(m) do
            error("boom")
        end
        @test !m.quiet
        # No monitor at all is the common case in these tests, and the body still
        # runs and still returns what it returned.
        @test Runtests.Private.with_status_line_off(nothing) do
            :ran
        end === :ran
    end

    @testset "the status line never outgrows one row" begin
        # `\r\e[2K` erases the row the cursor is on. A line wider than the terminal
        # wraps onto several, so the next redraw would leave all but its last row
        # behind.
        _, run = shared_basic_w2()
        saved_mon = run.monitor
        try
            plain(s) = replace(s, r"\e\[[0-9;?]*[a-zA-Z]" => "")
            drawn(cols) = withenv("COLUMNS" => string(cols)) do
                with(Runtests.Private.TTY_OVERRIDE => true) do
                    run.monitor = Monitor(run)
                    @test run.monitor.columns == cols
                    out = String(take!(copy(status_update!(run.monitor, "x"))))
                    out[findlast("\r\e[2K", out).stop + 1:end]
                end
            end
            for cols in (200, 100, 60, 30, 12)
                line = drawn(cols)
                @test textwidth(plain(line)) <= cols
                # Cut between characters, not through one: a half-written glyph is
                # what a byte-count truncation would leave.
                @test isvalid(line)
            end
            # Wide enough for the whole line, and it is not cut at all.
            @test textwidth(plain(drawn(400))) == textwidth(plain(drawn(0)))

            # In colour: the escape codes take no columns and are kept or cut whole, and
            # a line cut inside a colour still ends by resetting it.
            fits(s, cols) = Runtests.Private.bytes_within(codeunits(s), 1, ncodeunits(s), cols)
            @test fits("abcdef", 4) == 4
            @test fits("\e[32mabcdef\e[0m", 4) == ncodeunits("\e[32mabcd")
            @test fits("\e[1;32mab\e[0mcdef", 4) == ncodeunits("\e[1;32mab\e[0mcd")
            @test fits("ab\e[32m", 4) == ncodeunits("ab\e[32m")
            m = withenv(() -> with(() -> Monitor(run), Runtests.Private.TTY_OVERRIDE => true), "COLUMNS" => "4")
            truncate(m.linebuf, 0)
            print(m.linebuf, "\e[32mabcdef\e[0m")
            Runtests.Private.clip_status!(m, 0)
            @test String(take!(m.linebuf)) == "\e[32mabcd\e[0m"
        finally
            run.monitor = saved_mon
        end
    end

    @testset "while the queue runs, the line counts its compiles and names the oldest" begin
        P = Runtests.Private
        p, run = shared_basic_w1()
        saved_mon = run.monitor
        plain_text(line) = replace(line, r"\e\[[0-9;]*m" => "")
        try
            with(P.TTY_OVERRIDE => true) do
                m = run.monitor = Monitor(run)
                items = string("INFO · ", lpad(@atomic(run.ndone), ndigits(nitems(p))), "/", nitems(p), " · ",
                               @atomic(run.nonpass), " failed")
                # No test worker runs before the tests: the line names them from then on.
                P.set_phase!(m, P.PHASE_SETUP)
                plain = status_line(m)
                @test startswith(plain, P.MARK_INFO)
                @test occursin(items, plain_text(plain))
                @test !occursin("precompiling", plain)
                @test !occursin("workers", plain)
                P.set_phase!(m, P.PHASE_TEST)
                @test occursin(r" · \d+/1 workers", status_line(m))
                P.set_phase!(m, P.PHASE_SETUP)
                # From before the first compile until the helpers are down, with a compile in
                # flight or not: the white square, and the compiles counted in place of the
                # items. No test worker runs yet, so a queue without helpers names no workers.
                P.queue_started!(12, 0)
                @atomic P.QUEUE_PROGRESS.done += 3
                @atomic P.QUEUE_PROGRESS.failed += 1
                between = status_line(m)
                @test startswith(between, P.PRECOMPILE_MARK_INFO)
                @test occursin("INFO ·  3/12 · 1 failed · ", plain_text(between))
                @test !occursin("workers", between)
                @test !occursin("precompiling", between)
                # A queue with helpers counts them as the workers: those up, of all it has.
                P.queue_started!(12, 2)
                @atomic P.QUEUE_PROGRESS.live += 1
                @test occursin("INFO ·  0/12 · 0 failed · 1/2 workers · ", plain_text(status_line(m)))
                P.compiling_started(1, "SomePackage")
                line = status_line(m)
                @test startswith(line, P.PRECOMPILE_MARK_INFO)
                @test occursin("precompiling SomePackage", line)
                P.compiling_ended(1)
                P.queue_ended!()
                after = status_line(m)
                @test startswith(after, P.MARK_INFO)
                @test occursin(items, plain_text(after))
                @test isempty(P.compiling_names())
            end
        finally
            run.monitor = saved_mon
        end
    end

    @testset "a run that throws before its first item takes the line down" begin
        # A run that falls over before its test phase — a setup that will not
        # compile, an environment that will not resolve — takes the line down too:
        # left pinned, whatever prints the error would write on top of it.
        dir = make_pkg("SetupThrows")
        setup = string("Boom", string(hash(dir); base=16))
        mkpath(joinpath(dir, "test", "testsetups"))
        write(joinpath(dir, "test", "testsetups", setup * ".jl"),
              "module $setup\nerror(\"this setup refuses to compile\")\nend\n")
        write(joinpath(dir, "test", "a_test.jl"), """
        @testitem "uses it" begin
            using $setup
            @test true
        end
        """)
        thrown, out = capture_run() do
            with(Runtests.Private.TTY_OVERRIDE => true) do
                try
                    p, target = prepare((dir,); workers=1, logs=:issues, monitor=true)
                    execute(p, target)
                    nothing
                catch e
                    e
                end
            end
        end
        @test thrown isa Runtests.ConfigError
        @test occursin("failed to precompile", sprint(showerror, thrown))
        # Taking the monitor down erases what it had drawn, so the last thing on
        # the terminal is the erase and not half a status line.
        @test endswith(out, "\r\e[2K")
    end

    @testset "a warning from the monitor's own task gets a line of its own" begin
        # The monitor's task warns when memory runs short, and the run starts it
        # before its own logger is in place. Written as the process's logger writes,
        # the warning went to stderr and continued the status line just drawn.
        p, target = prepare((fixture("Basic.jl"),); workers=0, logs=:issues, monitor=false,
                            memory_threshold=0.001)
        run = execute(p, target)
        rm(run.scratch; force=true, recursive=true)
        _, out = capture_run() do
            with(Runtests.Private.TTY_OVERRIDE => true) do
                m = run.monitor = Monitor(run)
                set_phase!(m, PHASE_TEST)
                # Every machine has more than a thousandth of its memory in use, so
                # the first sample warns.
                start_monitor!(m)
                timedwait(() -> m.stats.guard_actions > 0, 30.0)
                stop_monitor!(m)
            end
        end
        at = findfirst("Warning: Runtests: memory is at", out)
        @test at !== nothing
        if at !== nothing
            # What is on the warning's row before it: the status line was drawn
            # there, and it must have been erased, leaving nothing visible.
            row = out[something(findprev(==('\n'), out, at.start), 0) + 1:prevind(out, at.start)]
            left = last(split(row, "\r\e[2K"))
            @test isempty(replace(left, r"\e\[[0-9;]*m" => "", "┌ " => "", r"\s" => ""))
        end
    end

    @testset "what is written once the monitor stops starts its own row" begin
        # A stopped monitor draws nothing, so `printline` does not erase before it
        # writes: stopping has to take the line down in the same step, or a writer
        # that goes the moment it sees the stop, as a warning on a slow machine does,
        # continues the pinned line.
        p, target = prepare((fixture("Basic.jl"),); workers=0, logs=:issues, monitor=false)
        run = execute(p, target)
        rm(run.scratch; force=true, recursive=true)
        _, out = capture_run() do
            with(Runtests.Private.TTY_OVERRIDE => true) do
                m = run.monitor = Monitor(run)
                set_phase!(m, PHASE_TEST)
                start_monitor!(m)
                timedwait(() -> m.last_print > 0, 30.0)   # the line is up
                writer = Threads.@spawn begin
                    while !(@atomic m.stop)
                        yield()
                    end
                    printline(run, "WRITTEN")
                end
                stop_monitor!(m)
                wait(writer)
            end
        end
        at = findfirst("WRITTEN", out)
        @test at !== nothing
        if at !== nothing
            row = out[something(findprev(==('\n'), out, at.start), 0) + 1:prevind(out, at.start)]
            @test isempty(replace(last(split(row, "\r\e[2K")), r"\e\[[0-9;]*m" => "", r"\s" => ""))
        end
    end

    @testset "nothing is drawn while the line is withdrawn" begin
        # The drawing path exists only on a terminal, and a test suite's output is
        # a pipe; `TTY_OVERRIDE` is how it is reached without arranging one.
        p, target = prepare((fixture("Basic.jl"),); workers=0, logs=:issues, monitor=false)
        run = execute(p, target)
        rm(run.scratch; force=true, recursive=true)
        _, out = capture_run() do
            with(Runtests.Private.TTY_OVERRIDE => true) do
                # Not started: the sampling task would draw on its own clock, and
                # what is under test is what the printing path does.
                run.monitor = Monitor(run)
                run.monitor.tty || error("the override did not reach the monitor")
                set_phase!(run.monitor, PHASE_TEST)
                printline(run, "OUTSIDE")
                with_status_line_off(run.monitor) do
                    printline(run, "INSIDE")
                end
            end
        end
        @test occursin("OUTSIDE", out)
        @test occursin("INSIDE", out)
        # A line printed with the status line up carries it along; the same call
        # inside the withdrawal writes the line and stops there.
        after_outside = out[findfirst("OUTSIDE", out).stop:findfirst("INSIDE", out).start]
        after_inside = out[findfirst("INSIDE", out).stop:end]
        @test occursin(Runtests.Private.MARK_INFO, after_outside)
        @test !occursin(Runtests.Private.MARK_INFO, after_inside)
    end

    @testset "brief setup stays quiet until precompiling starts, setup runs long, or testing begins" begin
        p, target = prepare((fixture("Basic.jl"),); workers=0, logs=:issues, monitor=false)
        run = execute(p, target)
        rm(run.scratch; force=true, recursive=true)
        P = Runtests.Private
        _, out = capture_run() do
            with(P.TTY_OVERRIDE => true) do
                m = run.monitor = Monitor(run)
                # Right after start in PHASE_SETUP with no precompile queue: suppressed.
                P.maybe_print(m)
                @test m.last_print == 0.0
                @test !P.drawing(m)
                printline(run, "DURING_FAST_SETUP")
                # Once precompilation actually starts, drawing turns on immediately.
                P.queue_started!(3, 0)
                try
                    @test P.drawing(m)
                    printline(run, "DURING_QUEUE")
                finally
                    P.queue_ended!()
                end
                # Once drawn during setup, subsequent lines keep erasing/redrawing it.
                @test P.drawing(m)

                # Fresh monitor: once SETUP_STATUS_DELAY_S elapses, setup draws on its own.
                m2 = run.monitor = Monitor(run)
                @atomic phase_stats(m2.stats, PHASE_SETUP).entered = time() - P.SETUP_STATUS_DELAY_S - 0.5
                @test P.drawing(m2)
                P.maybe_print(m2)
                @test m2.last_print > 0.0
            end
        end
        fast = out[findfirst("DURING_FAST_SETUP", out).stop:findfirst("DURING_QUEUE", out).start]
        @test !occursin(P.MARK_INFO, fast)
        @test !occursin(P.PRECOMPILE_MARK_INFO, fast)
        after_queue = out[findfirst("DURING_QUEUE", out).stop:end]
        @test occursin(P.PRECOMPILE_MARK_INFO, after_queue)
    end

    @testset "off-TTY setup does not print an initial INFO line before print_interval or testing" begin
        p, target = prepare((fixture("Basic.jl"),); workers=0, logs=:issues, monitor=false)
        run = execute(p, target)
        rm(run.scratch; force=true, recursive=true)
        P = Runtests.Private
        Sample = P.Sample
        _, out = capture_run() do
            with(P.TTY_OVERRIDE => false) do
                m = run.monitor = Monitor(run; print_interval = 30.0)
                m.last_sample = Sample(3.0f0, P.PHASE_SETUP, Int16(1), Int16(0), Int64(100), Int64(100), Int32(1),
                                       Int64(50), Int64(100), 0.1f0, -1.0f0)
                # Even past SETUP_STATUS_DELAY_S and with precompilation active, no stray
                # initial `setup` INFO line prints before `print_interval`.
                @atomic phase_stats(m.stats, P.PHASE_SETUP).entered = time() - P.SETUP_STATUS_DELAY_S - 1.0
                P.maybe_print(m)
                @test m.last_print == 0.0
                P.queue_started!(4, 0)
                try
                    P.maybe_print(m)
                    @test m.last_print == 0.0
                finally
                    P.queue_ended!()
                end
                # Transitioning to PHASE_TEST prints immediately.
                P.set_phase!(m, P.PHASE_TEST)
                m.last_sample = Sample(4.0f0, P.PHASE_TEST, Int16(1), Int16(0), Int64(100), Int64(100), Int32(1),
                                       Int64(50), Int64(100), 0.1f0, -1.0f0)
                P.maybe_print(m)
                @test m.last_print > 0.0
                @test m.last_phase_printed === P.PHASE_TEST
            end
        end
        info_lines = filter(l -> occursin("· INFO ·", l), collect(eachsplit(out, '\n')))
        @test length(info_lines) == 1
        @test occursin("testing ", only(info_lines))
    end

    @testset "off-TTY cadence skips clock lines within 5s but fires immediately on memory or CPU thresholds" begin
        p, target = prepare((fixture("Basic.jl"),); workers=0, logs=:issues, monitor=false)
        run = execute(p, target)
        rm(run.scratch; force=true, recursive=true)
        Sample = Runtests.Private.Sample
        PHASE_TEST = Runtests.Private.PHASE_TEST
        maybe_print = Runtests.Private.maybe_print
        nthreads = Float32(Runtests.Private.Platform.cpu_count())

        _, out = capture_run() do
            with(Runtests.Private.TTY_OVERRIDE => false) do
                m = Monitor(run; print_interval = 30.0)
                now = time()
                m.last_phase_printed = PHASE_TEST
                m.last_sample = Sample(1.0f0, PHASE_TEST, Int16(1), Int16(0), Int64(100), Int64(100), Int32(1),
                                       Int64(50), Int64(100), 0.1f0, -1.0f0)
                # Simulate a progress status line 2 seconds ago and a 30s clock tick due right now:
                # clock tick should be skipped, while `next_print` still advances by 30s.
                m.last_print = now - 2.0
                m.next_print = now - 0.1
                m.done_reported = 0
                maybe_print(m)
                @test m.next_print >= now + 29.0
                @test m.last_print ≈ now - 2.0

                # Crossing a memory pressure threshold (90%) fires immediately even 2s after last_print.
                m.last_sample = Sample(2.0f0, PHASE_TEST, Int16(1), Int16(0), Int64(100), Int64(100), Int32(1),
                                       Int64(92), Int64(100), 0.1f0, -1.0f0)
                maybe_print(m)
                @test m.last_print >= now
                t_mem = m.last_print

                # Hovering / dancing across 90% within the 30s cooldown stays quiet.
                m.last_sample = Sample(3.0f0, PHASE_TEST, Int16(1), Int16(0), Int64(100), Int64(100), Int32(1),
                                       Int64(89), Int64(100), 0.1f0, -1.0f0)
                maybe_print(m)
                m.last_sample = Sample(4.0f0, PHASE_TEST, Int16(1), Int16(0), Int64(100), Int64(100), Int32(1),
                                       Int64(91), Int64(100), 0.1f0, -1.0f0)
                maybe_print(m)
                @test m.last_print == t_mem

                # Crossing CPU >= 100% fires immediately even within 5s of last_print.
                m.last_print = time() - 1.0
                t_before_cpu = m.last_print
                m.last_sample = Sample(5.0f0, PHASE_TEST, Int16(1), Int16(0), Int64(100), Int64(100), Int32(1),
                                       Int64(91), Int64(100), nthreads * 1.1f0, -1.0f0)
                maybe_print(m)
                @test m.last_print > t_before_cpu
                t_cpu = m.last_print

                # Dancing across CPU 100% within the 30s cooldown stays quiet.
                m.last_sample = Sample(6.0f0, PHASE_TEST, Int16(1), Int16(0), Int64(100), Int64(100), Int32(1),
                                       Int64(91), Int64(100), nthreads * 0.5f0, -1.0f0)
                maybe_print(m)
                m.last_sample = Sample(7.0f0, PHASE_TEST, Int16(1), Int16(0), Int64(100), Int64(100), Int32(1),
                                       Int64(91), Int64(100), nthreads * 1.2f0, -1.0f0)
                maybe_print(m)
                @test m.last_print == t_cpu
            end
        end
        info_lines = filter(l -> startswith(l, Runtests.Private.MARK_INFO * " "), collect(eachsplit(out, '\n')))
        @test length(info_lines) == 2
    end

    @testset "stop_monitor! wakes monitor_loop promptly without waiting out the interval" begin
        _, run = shared_basic_w1()
        saved_mon = run.monitor
        try
            m = run.monitor = Monitor(run; interval = 10.0)
            _, out = capture_run() do
                start_monitor!(m)
                # Wait until the monitor task has entered `wait_interval` and installed its timer.
                deadline = time() + 5.0
                while time() < deadline
                    has_timer = @lock m.stop_lock m.stop_timer !== nothing
                    has_timer && break
                    sleep(0.005)
                end
                t0 = time()
                stop_monitor!(m)
                @test time() - t0 < 2.0
            end
            @test !occursin("resource monitor stopped", out)
            @test (@lock m.stop_lock m.stop_timer === nothing)
        finally
            run.monitor = saved_mon
        end
    end
end
