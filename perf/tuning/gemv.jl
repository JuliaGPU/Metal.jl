# Sweep of the launch parameters of the matrix-vector kernels over fresh allocations, next to
# the GEMM kernels that ran these products before them and to MPSGraph.
#   julia --project gemv.jl SUITE      (env T=Float32|Float16|BFloat16, ROUNDS=3, REPS=5, VERIFY=1, SHAPES=filter substring)
# SUITE is n, for `A·x`, or t, for `transpose(A)·x`.
# Prints `G,host,suite,T,M,K,round,method,wall_ms,ncalls,relerr,thermal,low_power` for a product
# with `M` outputs and an `x` of length `K`, where `thermal` and `low_power` are the conditions
# that the row was timed in (see `conditions.jl`) and `method` is one of
# - `rule`: the parameters that `gemv_config` selects, which the `# shape` line before the
#   rows of a shape has;
# - explicit ones: `R4.KT8.U4` for `gemv_n_kernel!`, `C4.V4.WC1.WK8` for `gemv_t_kernel!`
#   (`C4.V4.WC1.WK1.LC8` with lanes side by side across the outputs);
# - `dot`: the reductions of GPU arrays, which take a single output with a long x;
# - `tensor` and `simd`: the GEMM kernels, forced, and `mpsgraph`: `MPSGraphs.matvecmul!`;
# - `tensor.16x8.s32`: the tensor kernel with an explicit tile or number of slices, named by
#   the tile and the slices that it ran with, for the shapes where it is the faster kernel.
#   The `# shape` line has those that its rules select, which is what `tensor` runs with.
# Per shape and round: one fresh allocation, methods in shuffled order. Each method: warm-up,
# then NC calls per sample (NC chosen so a sample takes >= ~15 ms), best of REPS wall samples;
# a call that takes over half a second is timed once. In the first round, `relerr` is the
# error against a Float64 CPU product: most of the explicit parameters are never selected, so
# nothing else has run the kernels with them.
using Metal, LinearAlgebra, Printf, Statistics, Random, BFloat16s
include(joinpath(@__DIR__, "conditions.jl"))
const HOST = "host"
const REPS = parse(Int, get(ENV, "REPS", "5"))
const ROUNDS = parse(Int, get(ENV, "ROUNDS", "3"))
const T = eval(Symbol(get(ENV, "T", "Float32")))
const FILTER = get(ENV, "SHAPES", "")
const VERIFY = get(ENV, "VERIFY", "1") == "1"
# MPSGraphs.matvecmul! aborted the process on the M6 for Float32 matrices with 65536 rows
# (as `auto.jl` skips them)
const APPLE10 = Metal.gemm_tensor_family() >= 10

function wall(f, nc)
    best = Inf
    for _ in 1:REPS
        t = @elapsed begin
            for _ in 1:nc; f(); end
            Metal.synchronize()
        end
        best = min(best, t)
    end
    best / nc * 1e3
end

# Explicit parameters as `gemv_config` returns them: the threads per threadgroup, the
# threadgroups, and the parameters of the kernel.
# A·x: R rows per thread, KT simdgroups that split K, U columns per step of the unrolled loop.
launch_n(M, (R, KT, U)) = (32 * KT, cld(M, 32 * R), (R, KT, U))
# transpose(A)·x: C outputs per thread, V elements per lane and step, WC simdgroups across
# the outputs, WK that split K, and LC runs of lanes side by side across the outputs (1: all
# 32 lanes split K).
launch_t(M, (C, V, WC, WK, LC)) = (32 * WC * WK, cld(M, WC * LC * C), (C, V, WC, WK, LC))

name_n((R, KT, U)) = "R$R.KT$KT.U$U"
name_t((C, V, WC, WK, LC)) = "C$C.V$V.WC$WC.WK$WK" * (LC == 1 ? "" : ".LC$LC")

# The parameters to time for a product whose rule is `rule`. Every combination of the two that
# matter most, within the 512 threads and the 2048 partial sums per threadgroup that the rule
# stays within, and the others around the rule's pick only. A thread of `gemv_n_kernel!` takes
# at least R rows, so there need to be as many.
function configs_n(M, (R0, KT0, U0))
    cs = [(R, KT, 4) for R in (1, 2, 4, 8) for KT in (1, 2, 4, 8, 16) if R <= M && R * KT <= 64]
    append!(cs, [(R0, KT0, U) for U in (2, 8)])
    return unique(cs)
end
function configs_t(K, (C0, V0, WC0, WK0, LC0))
    cs = [(4, V, 1, WK, 1) for V in (1, 2, 4) for WK in (1, 2, 4, 8, 16)]
    append!(cs, [(4, 4, 2, WK, 1) for WK in (1, 2, 4, 8)])
    append!(cs, [(C, V0, WC0, WK0, LC0) for C in (2, 8)])
    # every layout of the lanes for a short x, and a few around the length where the rule
    # goes back to all of them splitting K
    if K <= 256
        append!(cs, [(4, V, 1, 1, LC) for LC in (2, 4, 8, 16, 32) for V in (1, 2, 4) if V <= K])
    end
    return unique(cs)
end

# The tile and the number of slices that `gemm_tensor!` runs the product with, given the
# keywords `kw`, as a name: its rules select the tile sides and the slices that aren't given.
function tensor_plan(tA, M, K; kw...)
    p = Metal.gemm_tensor_plan(M, 1, K; family = Metal.gemm_tensor_family(),
                               tier = Metal.gemm_tensor_tier(), cores = Metal.gemm_tensor_cores(),
                               narrow = sizeof(T) <= 2, trA = tA != 'N', kw...)
    return "$(p.tile[1])x$(p.tile[2]).s$(p.slices)"
end

# Keywords of `gemm_tensor!` to time next to its rules, by the name of their plan: tiles of
# every height, with the widths that the rules use for a single column, the 64×32 that is
# fastest for 2 to 16 columns of 2-byte inputs on the M5 and M6, and numbers of slices up to
# well past the 32 that the rule stops at. A rule that falls back to the tensor kernel
# should be set against the best that it does, not against rules for its tile and slices
# that weren't fitted to single columns.
function tensor_variants(tA, M, K)
    kws = NamedTuple[(; tile_m, tile_n) for (tile_m, tile_n) in ((8, 16), (8, 32), (16, 8), (32, 8), (64, 8), (64, 16), (64, 32))]
    append!(kws, [(; splits) for splits in (1, 8, 32, 64, 128, 256, 512, 1024, 4096) if K ÷ splits >= 128])
    variants = Dict(tensor_plan(tA, M, K; kw...) => kw for kw in kws)
    delete!(variants, tensor_plan(tA, M, K))
    return sort!(collect(variants); by = first)
end

function measure(suite, tA, M, K; tensor = false)
    label = "$(M)x$(K)$(tA)"
    isempty(FILTER) || occursin(FILTER, label) || return
    rule = Metal.gemv_config(tA, M, K)[3]
    rule_name = Metal.gemv_as_dot(tA, M, K) ? "dot" : tA == 'N' ? name_n(rule) : name_t(rule)
    launches = tA == 'N' ? [name_n(c) => launch_n(M, c) for c in configs_n(M, rule)] :
                           [name_t(c) => launch_t(M, c) for c in configs_t(K, rule)]
    slow = Set{String}()
    println("# shape $label load=$(round(Sys.loadavg()[1], digits=2)) rule=$rule_name tensor=$(tensor_plan(tA, M, K))")
    for rnd in 1:ROUNDS
        Ah = T.(rand(Float32, tA == 'N' ? (M, K) : (K, M)) .- 0.5f0)
        xh = T.(rand(Float32, K) .- 0.5f0)
        A = MtlArray(Ah); x = MtlArray(xh); y = MtlArray(zeros(T, M))
        ym = reshape(y, M, 1); xm = reshape(x, K, 1)
        op = Metal.gemv_operands(ym, A, xm, tA, 'N')
        op === nothing && error("the matrix-vector kernels don't take $label of $T")
        meths = Pair{String,Function}["rule" => () -> Metal.gemv_native!(op, 1, 0)]
        for (name, (threads, groups, params)) in launches
            forced = merge(op, (; threads, groups, params, dot = false))
            push!(meths, name => () -> Metal.gemv_native!(forced, 1, 0))
        end
        if M == 1
            asdot = merge(op, (; dot = true))
            push!(meths, "dot" => () -> Metal.gemv_native!(asdot, 1, 0))
        end
        push!(meths, "tensor" => () -> Metal.gemm!(ym, tA, 'N', A, xm, 1, 0; kernel = :tensor))
        if tensor && Metal.supports_tensor_matmul(ym, A, xm, tA, 'N', 1, 0)
            for (name, kw) in tensor_variants(tA, M, K)
                push!(meths, "tensor.$name" => () -> Metal.gemm_tensor!(ym, A, xm, 1, 0, tA, 'N'; kw...))
            end
        end
        push!(meths, "simd" => () -> Metal.gemm!(ym, tA, 'N', A, xm, 1, 0; kernel = :simd))
        if !(APPLE10 && T === Float32 && M >= 65536)
            push!(meths, "mpsgraph" => () -> Metal.MPSGraphs.matvecmul!(y, A, x, 1, 0; tA))
        end
        ref = !VERIFY || rnd > 1 ? nothing :
              tA == 'N' ? Float64.(Ah) * Float64.(xh) : transpose(Float64.(Ah)) * Float64.(xh)
        times = Dict{String,Float64}()
        # compile everything, then keep the GPU busy so its clocks are up before measuring
        for (_, f) in meths; try f() catch end; end
        Metal.synchronize()
        t0 = time()
        while time() - t0 < 0.3
            last(meths[1])(); Metal.synchronize()
        end
        for (name, f) in shuffle(meths)
            name in slow && continue
            try
                cool_down(() -> (f(); Metal.synchronize()))
                before = conditions()
                err = NaN
                fill!(y, zero(T)); f(); Metal.synchronize()
                ref === nothing || (err = norm(Float64.(Array(y)) .- ref) / norm(ref))
                t1 = @elapsed (f(); Metal.synchronize())
                nc = clamp(round(Int, 0.015 / t1), 1, 64)
                w = t1 > 0.5 ? t1 * 1e3 : wall(f, nc)
                times[name] = w
                @printf("G,%s,%s,%s,%d,%d,%d,%s,%.4f,%d,%.3g,%s,%s\n", HOST, suite, T, M, K, rnd, name, w,
                        nc, err, conditions(before)...)
            catch e
                println("ERR,$name,$T,$M,$K,", replace(first(sprint(showerror, e), 200), '\n' => ' '))
            end
            flush(stdout)
        end
        if rnd == 1 && !isempty(times)
            best = minimum(values(times))
            for (k, v) in times
                v > 3best && push!(slow, k)
            end
        end
        meths = op = A = x = y = ym = xm = nothing; GC.gc()
    end
end

suite = ARGS[1]
println("# host=$HOST device=$(Metal.device().name) arch=$(Metal.device().architecture.name) cores=$(Metal.num_gpu_cores()) family=$(Metal.gemm_tensor_family()) macos=$(Metal.macos_version()) load=$(Sys.loadavg()) suite=$suite T=$T ROUNDS=$ROUNDS REPS=$REPS")
flush(stdout)

# the shapes of the benchmarks of the kernels, in both suites
const GENERAL = ((1024, 1024), (4096, 4096), (16384, 16384), (65536, 4096), (4096, 65536),
                 (256, 65536), (65536, 256))

if suite == "n"
    # Few rows: on an M2 Max the kernel is slower than the GEMM one it replaced below about
    # 1500 rows of a matrix of 2^24 elements (1×2^24 6.7×, 256×65536 2.3×), with any of its
    # parameters, and a row count to fall back below may depend on the size.
    for M in (1, 16, 64, 512, 1024, 1536, 2048)
        measure(suite, 'N', M, 2^24 ÷ M; tensor = true)
    end
    for M in (1, 16, 64, 256)
        measure(suite, 'N', M, 2^20 ÷ M; tensor = true)
    end
    # A single row around the length of x from which it goes to the reductions as a dot
    # product (`Metal.gemv_as_dot`), where the kernel and the `dot` method cross.
    for K in (4096, 16384, 65536)
        measure(suite, 'N', 1, K)
    end
    # rows that don't fill the last thread's
    for (M, K) in ((4097, 4096), (2050, 2048), (65537, 2048))
        measure(suite, 'N', M, K)
    end
    for (M, K) in GENERAL
        measure(suite, 'N', M, K)
    end
elseif suite == "t"
    # Short columns: with V elements per lane and all 32 lanes of a simdgroup splitting K,
    # only K/V of them have any, and on an M2 Max the kernel was slower like that than the
    # GEMM one it replaced below 64 (K = 1 3.9×, 16 2.6×). The explicit parameters include
    # the layouts with lanes side by side across the outputs.
    for K in (1, 4, 16, 32, 64, 128)
        measure(suite, 'T', 2^24 ÷ K, K; tensor = true)
    end
    for K in (4, 16, 64)
        measure(suite, 'T', 2^20 ÷ K, K; tensor = true)
    end
    # a single output, which goes to the reductions as a dot product, and three around the
    # length of x from which it does, where the kernel and the `dot` method cross
    measure(suite, 'T', 1, 2^24; tensor = true)
    for K in (32768, 131072, 524288)
        measure(suite, 'T', 1, K)
    end
    for (M, K) in GENERAL
        measure(suite, 'T', M, K)
    end
else
    error("unknown suite $suite")
end
