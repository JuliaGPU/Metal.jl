using GPUCompiler
using LLVM: LLVM

# `:table` restores `can_persist_results`, so compiled kernels ride in the package image
# and a fresh session can launch them without invoking the compiler. This is demonstrated
# with a user package that precompiles a broadcast kernel; a separate process then launches
# it and counts compiler invocations (`Metal.compilations`).
#
# On the Julia 1.13 pre-releases, external CodeInstances from a precompile workload survive
# only flakily (a known Julia serialization bug — GPUCompiler's own precompile test skips the
# equivalent check on 1.13). The zero-compilation goal is therefore skipped there, and
# checked again from 1.13.0 on.

# the mechanism itself; on LLVM < 17 (Julia < 1.12) Metal falls back to session-local
# `:bake` and forgoes persistence, and the boxed-union workload kernel cannot compile,
# so the whole demonstration is 1.12+
if GPUCompiler.supports_relocatable_ir() && LLVM.version() >= v"17"
    local dev = Metal.device()
    local cfg = Metal.compiler_config(dev; kernel=true, name=nothing)
    local src = Metal.methodinstance(typeof(identity), Tuple{Nothing}, Base.get_world_counter())
    local job = GPUCompiler.CompilerJob(src, cfg, Base.get_world_counter())
    @test GPUCompiler.can_persist_results(job)

    mktempdir() do load_path
        # The workload precompiles both a plain (relocation-free) broadcast kernel and a
        # relocation-carrying kernel: the isbits-`Union` return boxes a non-smalltag `RGB`
        # constant, whose header word is a `DataType` relocation. Delivering that word through
        # the kernel state's relocation table keeps the metallib session-portable, so it now
        # precompiles (the old session-local bake refused to). Both must launch in the fresh
        # process without re-invoking the compiler.
        write(joinpath(load_path, "MetalPersistWorkload.jl"), """
        module MetalPersistWorkload
        using Metal, PrecompileTools
        struct RGB; r::Int32; g::Int32; b::Int32; end
        @noinline produce(cond::Bool, a::Int32) = cond ? a : RGB(11, 22, 33)
        function reloc_kernel(out, cond::Bool, a::Int32)
            x = produce(cond, a)
            @inbounds out[1] = x isa RGB ? x.r : Int32(-2)
            return
        end
        checked_kernel(a, i) = (a[i] = 1f0; return)
        @compile_workload begin
            let a = MtlArray(Float32[1, 2, 3])
                a .+ 1f0
                Metal.synchronize()
            end
            let out = Metal.zeros(Int32, 1)
                @metal threads=1 reloc_kernel(out, false, Int32(7))
                Metal.synchronize()
            end
            let a = Metal.zeros(Float32, 1)
                @metal threads=1 checked_kernel(a, 1)
                Metal.synchronize()
            end
        end
        end
        """)

        env = copy(ENV)
        # resolve Metal and PrecompileTools from the test environment, which (unlike Metal's
        # own project) is instantiated whether or not Metal is checked out as a workspace.
        # The workload directory goes last: preferences are only read from the workspace root
        # of the first entry, and without them the child would rebuild Metal and its extensions
        # into cache slots shared with the parent session's build.
        env["JULIA_LOAD_PATH"] = join([Base.load_path()..., load_path], Sys.iswindows() ? ';' : ':')
        jl = Base.julia_cmd()
        # `julia_cmd` propagates `--code-coverage` from the parent (CI runs tests under
        # coverage), and a coverage-enabled session refuses precompiled code for the packages
        # it tracks — the fresh process would recompile everything, defeating exactly what
        # this test measures. Run the child sessions without coverage.
        filter!(arg -> !startswith(arg, "--code-coverage"), jl.exec)

        # process A: precompile the workload package
        run(setenv(`$jl -e 'using MetalPersistWorkload'`, env))

        # process B: fresh session — load the image, launch both kernels, count compiler
        # invocations. The relocation-carrying kernel must also produce correct results, with
        # its relocation table resolved in this session.
        proc_b = raw"""
        using MetalPersistWorkload, Metal
        using .MetalPersistWorkload: reloc_kernel, checked_kernel
        c0 = Metal.compilations[]
        a = MtlArray(Float32[1, 2, 3])
        b = a .+ 1f0
        Metal.synchronize()
        out = Metal.zeros(Int32, 1)
        @metal threads=1 reloc_kernel(out, false, Int32(7))
        Metal.synchronize()
        # its throw sites come with it
        @metal threads=1 checked_kernel(Metal.zeros(Float32, 1), 2)
        exc = try Metal.synchronize(); nothing; catch err; err; end
        println("RESULT=", Array(b) == Float32[2, 3, 4] && Array(out)[1] == 11 &&
                           exc isa Metal.KernelException && exc.name == "BoundsError")
        println("COMPILATIONS=", Metal.compilations[] - c0)
        """
        out = read(setenv(`$jl -e $proc_b`, env), String)

        result = contains(out, "RESULT=true")
        m = match(r"COMPILATIONS=(\d+)", out)
        compilations = m === nothing ? -1 : parse(Int, m.captures[1])

        @test result
        # the headline: zero compiler invocations in the warm session. On the 1.13
        # pre-releases, external CodeInstances survive only flakily (see above), so
        # the count is skipped rather than marked broken: a lucky run would otherwise
        # error as an unexpected pass.
        # On 1.12 < 1.12.7, owned CodeInstances never revalidate after a cross-process
        # pkgimage load: `jl_record_edges` (staticdata_utils.c) skips empty-edge CIs,
        # leaving leaves like `Core.checked_trunc_sint` at the revalidation sentinel,
        # which transitively invalidates every kernel CI whose edge graph contains one.
        # The 1.13 serialization rework fixed this and 1.12.7 backported it (verified
        # empirically: 3 compilations on 1.12.6, 0 on 1.12.7); kernels still run on the
        # broken versions (recompiled once per session), so only the count is affected.
        if v"1.12-" <= VERSION < v"1.13-"
            # deterministic on 1.12: pre-1.12.7 always recompiles, 1.12.7+ never does
            @test compilations == 0 broken=(VERSION < v"1.12.7")
        else
            external_cis_flaky = v"1.13.0-" <= VERSION <= v"1.13.0-rc4"
            @test compilations == 0 skip=external_cis_flaky
        end
    end
end

# Loading Metal also loads package extensions that add methods (e.g. KernelAbstractions'
# `MetalExt`). If those invalidate Metal's precompiled compiler, the first kernel launch of a
# session recompiles it, which takes hundreds of milliseconds instead of a few.
let
    jl = Base.julia_cmd()
    filter!(arg -> !startswith(arg, "--code-coverage"), jl.exec)
    # Julia counts a compilation as a recompilation when the method instance had native code
    # before. The method instances that loading Metal invalidates are logged, so that the
    # ones that get compiled again can be named, along with what invalidated them.
    script = raw"""
        invalidations = ccall(:jl_debug_method_invalidation, Any, (Cint,), 1)
        using Metal
        ccall(:jl_debug_method_invalidation, Any, (Cint,), 0)
        a = MtlArray([1])

        # whether `mi` has native code for the current world
        field(x, f) = getfield(x, f, Base.isfieldatomic(typeof(x), f) ? :monotonic : :not_atomic)
        function compiled(mi::Core.MethodInstance)
            world = Base.get_world_counter()
            isdefined(mi, :cache) || return false
            ci = field(mi, :cache)
            while true
                field(ci, :min_world) <= world <= field(ci, :max_world) &&
                    field(ci, :invoke) != C_NULL && return true
                isdefined(ci, :next) || return false
                ci = field(ci, :next)
            end
        end
        invalidated = filter(!compiled, unique(filter(x -> x isa Core.MethodInstance, invalidations)))

        Base.cumulative_compile_timing(true)
        _, recompile = Base.cumulative_compile_time_ns()
        a .+ 1
        Metal.synchronize()
        recompile = Base.cumulative_compile_time_ns()[2] - recompile
        Base.cumulative_compile_timing(false)
        println("RECOMPILE=", recompile)

        # the log lists the invalidated method instances before the reason, a tag. inserting
        # a method logs intermediate tags, and ends with the method and its tag.
        causes = IdDict{Core.MethodInstance,Any}()
        pending = Core.MethodInstance[]
        for (i, x) in enumerate(invalidations)
            if x isa Core.MethodInstance
                push!(pending, x)
            elseif x isa String
                insertion = x in ("jl_method_table_insert", "invalidate_mt_cache")
                insertion && !(invalidations[i-1] isa Method) && continue
                cause = insertion ? invalidations[i-1] : x
                foreach(mi -> get!(causes, mi, cause), pending)
                empty!(pending)
            end
        end
        recompiled = filter(compiled, invalidated)
        for cause in unique(map(mi -> get(causes, mi, nothing), recompiled))
            println("invalidated by ", cause, ", and recompiled:")
            for mi in recompiled
                isequal(get(causes, mi, nothing), cause) && println("  ", mi)
            end
        end
        isempty(recompiled) || println("load order: ", join(Base.loaded_modules_array(), ", "))
        """
    env = copy(ENV)
    env["JULIA_LOAD_PATH"] = join(Base.load_path(), Sys.iswindows() ? ';' : ':')
    io = IOBuffer()
    run(pipeline(ignorestatus(setenv(`$jl -e $script`, env)); stdout=io, stderr=io))
    out = String(take!(io))
    m = match(r"RECOMPILE=(\d+)", out)
    # recompilation time in nanoseconds, or -1 if the child did not report it
    recompile = m === nothing ? -1 : parse(Int, m.captures[1])
    @test recompile == 0
    recompile == 0 || @error "Launching a kernel in a fresh session recompiled code, or failed:\n$out"
end

# a kernel that reaches an overlay shadowed by another one is dropped from a package image
# when it is loaded (see `Bool` in device/quirks.jl). Julia records the methods of a table
# that shadow a method as its `interferences`.
if hasfield(Method, :interferences)
    @testset "overlays do not shadow one another" begin
        shadowed = filter(Base.MethodList(Metal.method_table).ms) do m
            I = m.interferences
            any(i -> isassigned(I, i), eachindex(I))
        end
        @test isempty(shadowed)
    end
end
