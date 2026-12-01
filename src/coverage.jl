# Coverage. Each worker counts the lines of the package it runs and writes them to
# an LCOV tracefile when it exits. The run merges those files into one `lcov.info`
# at the package root, or the workspace root of a combined run. Julia writes a
# tracefile on normal exit and when a timed-out worker receives SIGTERM; it may be
# empty if no counted line ran. Windows terminates a timed-out worker outright, so
# it cannot write a tracefile. A worker that ran items and left none died without
# reporting what it counted.

# What the run's closing block says about coverage.
struct CoverageSummary
    path::String   # the merged tracefile
    files::Int     # files of `src/` and `ext/` it covers
    lines::Int     # lines of those it counts
    hit::Int       # of those, the lines that ran
    lost::Int      # workers that ran items and wrote no tracefile
    error::String  # why the merged tracefile could not be written, or empty
end

# Where a run's workers write their tracefiles, one per process.
coverage_dir(logdir::AbstractString) = joinpath(logdir, "coverage")

# Julia matches `@path` against the path a file was loaded from, which is resolved:
# the root as given can be a symlink, as a temporary directory on macOS is.
coverage_flags(root::AbstractString, dir::AbstractString) =
    ["--code-coverage=@" * realpath(root), "--code-coverage=" * joinpath(dir, "%p.info")]

"""
    merge_coverage(tracedir, roots, out; base = nothing) -> (files, lines, hit)

Sum the LCOV tracefiles in `tracedir` over the `src/` and `ext/` of each package in
`roots`, and write them to `out` as one. Output paths are relative to each package's
repository root (see [`repository_root`](@ref)), as Codecov and Coveralls expect.
Thus a package in a subdirectory keeps that directory before `src/` or `ext/`.
Outside a checkout, paths are relative to `base` when given, so packages of one
workspace remain distinct; otherwise they are relative to each package root.
Tracefiles include lines of compiled functions. The merge adds unreported function
body lines in those directories with a zero count, including lines in files that
were never loaded.
"""
merge_coverage(tracedir::AbstractString, root::AbstractString, out::AbstractString) = merge_coverage(tracedir, [root], out)

function merge_coverage(tracedir::AbstractString, packages::Vector{String}, out::AbstractString;
                        base::Union{Nothing, AbstractString} = nothing)
    # Each package's own path from the repository's root, or from `base` outside one,
    # empty at the root. A path in one package's `src/` is in no other package's `src/`
    # or `ext/`.
    sources = map(packages) do root
        repo = something(repository_root(root), base, Some(nothing))
        (unique([abspath(root), realpath(root)]),
         repo === nothing ? String[] : filter!(!=("."), splitpath(relpath(abspath(root), repo))))
    end
    # Line => times run, which several workers add to: an `Int64`, as a 32-bit `Int`
    # passes 2^31 and turns negative, and a negative count reads as a line not run.
    counts = Dict{String, Dict{Int, Int64}}()
    for f in readdir(tracedir; join = true)
        endswith(f, ".info") || continue
        cur_lines = nothing
        for line in eachline(f)
            if startswith(line, "SF:")
                cur_lines = nothing
                sf = SubString(line, 4)
                for (roots, prefix) in sources
                    file = package_source(sf, roots, prefix)
                    if file !== nothing
                        cur_lines = get!(Dict{Int, Int64}, counts, file)
                        break
                    end
                end
            elseif cur_lines !== nothing && startswith(line, "DA:")
                comma = findnext(',', line, 4)
                comma === nothing && continue
                comma2 = findnext(',', line, comma + 1)
                l = tryparse(Int, SubString(line, 4, comma - 1))
                n = tryparse(Int64, comma2 === nothing ? SubString(line, comma + 1) : SubString(line, comma + 1, comma2 - 1))
                if l === nothing || n === nothing
                    continue
                end
                cur_lines[l] = get(cur_lines, l, Int64(0)) + n
            elseif line == "end_of_record"
                cur_lines = nothing
            end
        end
    end
    for (root, (_, prefix)) in zip(packages, sources), dir in ("src", "ext")
        isdir(joinpath(root, dir)) || continue
        for (d, _, names) in walkdir(joinpath(root, dir)), name in names
            endswith(name, ".jl") || continue
            path = joinpath(d, name)
            lines = get!(Dict{Int, Int64}, counts, join([prefix; splitpath(relpath(path, root))], '/'))
            for l in function_body_lines(path)
                haskey(lines, l) || (lines[l] = 0)
            end
        end
    end
    filter!(((_, lines),) -> !isempty(lines), counts)
    total_lines, total_hit = open(out, "w") do io
        tl, th = 0, 0
        for file in sort!(collect(keys(counts)))
            lines = counts[file]
            println(io, "SF:", file)
            hit = 0
            for l in sort!(collect(keys(lines)))
                n = lines[l]
                n > 0 && (hit += 1)
                println(io, "DA:", l, ",", n)
            end
            nlines = length(lines)
            tl += nlines
            th += hit
            println(io, "LH:", hit)
            println(io, "LF:", nlines)
            println(io, "end_of_record")
        end
        (tl, th)
    end
    return (length(counts), total_lines, total_hit)
end

# A tracefile's source path as the report names it: a file of the package's `src/` or
# `ext/`, after the package's own path in its repository, `prefix`; or `nothing` for a
# file outside those.
function package_source(path::AbstractString, roots, prefix::Vector{String} = String[])
    for r in roots
        rel = try
            relpath(path, r)
        catch
            continue   # another drive, on Windows
        end
        parts = splitpath(rel)
        !isempty(parts) && first(parts) in ("src", "ext") && return join([prefix; parts], '/')
    end
    return nothing
end

"""
    function_body_lines(path) -> Vector{Int}

The lines of `path` inside the body of a function: `function`, the `f(x) = …` form
and `x -> …`, wherever they are written, in a module, a macro call or a quoted
block. Empty for a file that does not parse, which the package would not load.
"""
function function_body_lines(path::AbstractString)
    ex = try
        Meta.parseall(read(path, String); filename = path)
    catch
        return Int[]
    end
    lines = Int[]
    body_lines!(lines, ex, false)
    return unique!(sort!(lines))
end

function body_lines!(lines::Vector{Int}, ex, inside::Bool)
    if ex isa LineNumberNode
        inside && push!(lines, ex.line)
    elseif ex isa Expr
        if is_function_definition(ex)
            # The body, not the signature.
            for k in 2:length(ex.args)
                body_lines!(lines, ex.args[k], true)
            end
        else
            for a in ex.args
                body_lines!(lines, a, inside)
            end
        end
    end
    return lines
end

is_function_definition(ex::Expr) =
    (ex.head === :function && length(ex.args) >= 2) || ex.head === :-> ||
    (ex.head === :(=) && is_call_signature(ex.args[1]))

is_call_signature(s) =
    s isa Expr && (s.head === :call || (s.head in (:where, :(::)) && is_call_signature(s.args[1])))

# The run settings variables set, but for coverage, which says so on its own line.
function print_env_settings(io::IO, cfg)
    vars = [v for v in cfg.env_settings if first(v) != "RUNTESTS_COVERAGE"]
    isempty(vars) && return nothing
    print_wrapped_list(io, "set by the environment: ", (string(n, "=", v) for (n, v) in vars); sep = " · ")
    return nothing
end

# Effective overrides from gitignored `test/LocalTestItems.toml` (excluding `coverage`,
# which reports its source on its own line).
function print_local_settings(io::IO, p::Plan)
    function emit_one(cfg, root)
        isempty(cfg.local_config_file) && return nothing
        vars = [v for v in cfg.local_settings if first(v) != "coverage"]
        isempty(vars) && return nothing
        label = string("set by ", relpath_or_path(cfg.local_config_file, root), ": ")
        print_wrapped_list(io, label, (string(n, "=", v) for (n, v) in vars); sep = " · ")
        return nothing
    end
    emit_one(p.cfg, p.root)
    for k in eachindex(p.packages.root)
        p.packages.root[k] == p.root && continue
        emit_one(p.packages.cfg[k], p.root)
    end
    return nothing
end

# Whether the run counts coverage and what decided it, when something did.
function print_coverage_setting(io::IO, cfg)
    isempty(cfg.coverage_source) && return nothing
    println(io, "coverage: ", cfg.coverage ? "src/ and ext/, merged into lcov.info" : "off",
            " · set by ", cfg.coverage_source)
    return nothing
end

# The line the closing block gives coverage: how much ran, and where it was written.
function print_coverage(io::IO, cov::CoverageSummary, root::AbstractString)
    print(io, "coverage: ")
    if !isempty(cov.error)
        print(io, "not written, the run's result stands: ", cov.error)
    elseif cov.lines == 0
        print(io, "no lines counted in src/ or ext/")
    else
        print(io, round(100 * cov.hit / cov.lines; digits = 1), "% of ", cov.lines, " lines in ",
              plural(cov.files, "file"))
    end
    if isempty(cov.error)
        print(io, " · ")
        printstyled(io, relpath_or_path(cov.path, root); color = :light_black)
    end
    println(io)
    cov.lost > 0 && println(io, "coverage: none from ", plural(cov.lost, "worker"),
                            " that ran items and did not exit normally (killed or crashed)")
    return nothing
end

"""
    collect_coverage(run) -> CoverageSummary

Merge the run's tracefiles over each package's `src/` and `ext/` into `lcov.info` at
the package root, or the workspace root for a combined run, after workers exit.
Report how many workers that ran items left no tracefile. A merge failure is said
in the closing block without changing the run's verdict; an interrupt is rethrown.
"""
function collect_coverage(run)
    root = run.plan.root
    dir = coverage_dir(run.scratch)
    out = joinpath(root, "lcov.info")
    written = Set{Int32}()
    for f in (isdir(dir) ? readdir(dir) : String[])
        endswith(f, ".info") || continue
        pid = tryparse(Int32, chop(f; tail = 5))
        pid === nothing || push!(written, pid)
    end
    # Every worker has exited and been reaped before `collect_coverage` runs.
    lost = count(!in(written), run.item_pids)
    try
        files, lines, hit = merge_coverage(dir, run.plan.packages.root, out; base = root)
        return CoverageSummary(out, files, lines, hit, lost, "")
    catch e
        is_interrupt(e) && rethrow()
        return CoverageSummary(out, 0, 0, 0, lost, sprint(showerror, e))
    end
end
