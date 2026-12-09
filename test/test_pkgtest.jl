# The documented entry point, end to end: a package whose `test/runtests.jl` is
# `using Runtests; Runtests.runtests()`, run the way a user runs it and the way `Pkg.test`
# runs it. The test environment deliberately declares only Runtests — not `Test` —
# because a test item's `@test` has to work without it.
using Pkg: Pkg

@testset "Pkg.test entry point" begin
    runtests_root = dirname(@__DIR__)
    work = mktempdir()
    pkg = joinpath(work, "Standalone.jl")
    cp(fixture("Standalone.jl"), pkg)
    # Remove any untracked Manifest*.toml from the local fixture checkout so Pkg.test
    # does not choke on a manifest resolved by a different Julia version.
    for d in (pkg, joinpath(pkg, "test")), f in readdir(d)
        startswith(f, "Manifest") && endswith(f, ".toml") && rm(joinpath(d, f); force = true)
    end
    testenv = joinpath(pkg, "test")
    runs = joinpath(work, "runs")

    io = IOBuffer()
    orig = Base.active_project()
    deps = try
        Pkg.activate(testenv; io)
        Pkg.develop([Pkg.PackageSpec(path=runtests_root), Pkg.PackageSpec(path=pkg)]; io)
        sort!(collect(keys(Pkg.project().dependencies)))
    finally
        Base.set_active_project(orig)
    end
    @test deps == ["Runtests", "Standalone"]     # no Test, on purpose

    function run_script(cmd, logname)
        out = joinpath(work, logname)
        ok = open(out, "w") do io
            success(pipeline(ignorestatus(addenv(cmd, "RUNTESTS_RUNSTATE_DIR" => runs,
                                                 "JULIA_LOAD_PATH" => nothing));
                             stdout = io, stderr = io))
        end
        log = read(out, String)
        echo_captured(log)
        return ok, log
    end

    @testset "run directly, with the test environment active" begin
        ok, log = run_script(`$(Base.julia_cmd()) --startup-file=no --project=$testenv
                              $(joinpath(testenv, "runtests.jl"))`, "direct.log")
        @test ok
        @test occursin("Test Summary", log)
        @test !occursin("not found in current path", log)
    end

    @testset "run through Pkg.test, whose environment is a temporary one" begin
        pkg_for_test = pkg
        if VERSION < v"1.11"
            # Julia 1.10's Pkg.test errors ("can not merge projects") when `test/Manifest.toml`
            # also has the package under test `dev`'d; a 1.10 `test/Project.toml` only lists
            # test dependencies (Runtests here) and Pkg.test injects the package itself.
            pkg_for_test = joinpath(work, "StandalonePkgTest.jl")
            cp(fixture("Standalone.jl"), pkg_for_test)
            for d in (pkg_for_test, joinpath(pkg_for_test, "test")), f in readdir(d)
                startswith(f, "Manifest") && endswith(f, ".toml") && rm(joinpath(d, f); force = true)
            end
            develop_local_paths!(joinpath(pkg_for_test, "test"), [runtests_root])
        end
        script = joinpath(work, "viapkg.jl")
        write(script, """
        using Pkg
        Pkg.activate($(repr(pkg_for_test)); io=devnull)
        Pkg.test("Standalone")
        """)
        ok, log = run_script(`$(Base.julia_cmd()) --startup-file=no $script`, "viapkg.log")
        @test ok
        @test occursin("Test Summary", log)
        @test occursin("tests passed", log)
        # It found the package under test, not the temporary environment Pkg built.
        @test !occursin("no test files found", log)
    end
end
