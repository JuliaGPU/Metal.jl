# End-to-end `mul!` comparison of `matmul_alg` choices on the same allocations: for each round,
# allocate operands once, run every algorithm on them in shuffled order; repeat over fresh
# allocations. Signed inputs; the first round is checked against a Float64 CPU product.
# The suites leave out the products that `tiles.jl` and `gemv.jl` time next to MPSGraph, other
# than the quick ones (see `ELSEWHERE`).
# Prints `M,host,label,round,T,TC,M,N,K,tA,tB,α,β,alg,precision,wall_ms,relerr,auto,thermal,low_power`,
# where `auto` is the algorithm that `:auto` selects for the product, whichever one the row
# times, and `thermal` and `low_power` are the conditions that the row was timed in (see
# `conditions.jl`).
#   julia --project=env auto.jl SUITE [ALGS]     (ALGS: comma-separated, default native,MPSGraph)
using Metal, LinearAlgebra, Printf, Statistics, Random, BFloat16s
using Base.ScopedValues
include(joinpath(@__DIR__, "conditions.jl"))
const HOST = "host"
const REPS = parse(Int, get(ENV, "REPS", "5"))
const ROUNDS = parse(Int, get(ENV, "ROUNDS", "3"))
const ALGS = Symbol.(split(get(ARGS, 2, "native,MPSGraph"), ','))
# MPSGraphs.matvecmul! aborts the process on the M6 for Float32 matrices with 65536 rows
const APPLE10 = Metal.gemm_tensor_family() >= 10

# the time of a call, as `tiles.jl` and `gemv.jl` take it: the best of REPS samples of as many
# calls as take about 15 ms (at most 64) and a synchronization
function wall_ms(f)
    f(); Metal.synchronize()
    t1 = @elapsed (f(); Metal.synchronize())
    nc = clamp(round(Int, 0.015 / t1), 1, 64)
    ts = map(1:REPS) do _
        @elapsed begin
            for _ in 1:nc; f(); end
            Metal.synchronize()
        end
    end
    return minimum(ts) / nc * 1e3
end

# one call and a synchronization, median: the latency of an isolated small product
function lat_ms(f)
    f(); Metal.synchronize()
    ts = map(1:50) do _
        @elapsed begin f(); Metal.synchronize() end
    end
    return median(ts) * 1e3
end

opm(c, X) = c == 'N' ? X : transpose(X)

function relerr(C, A, B, α, β, tA, tB, C0)
    a = Float64.(Array(A)); b = Float64.(Array(B))
    ref = α .* (opm(tA, a) * opm(tB, b)) .+ β .* Float64.(C0)
    Ch = Float64.(Array(C))
    all(isfinite, Ch) || return Inf
    return norm(Ch .- ref) / norm(ref)
end

rnd(T, dims) = T <: Integer ? T.(rand(-3:3, dims)) : T.(rand(Float32, dims) .- 0.5f0)

# The products that other suites time with MPSGraph next to the kernel that `:native` runs,
# and with every tile, number of slices or set of parameters that its rules could select:
# `:auto` is scored for them from those results, under whatever rules, so they aren't timed
# again here. That is, unless something else about the call differs: α or β, the type of the
# output, the precision, or its latency being what is timed. Nor does it hold for a quick
# product: those suites call the kernels rather than `mul!`, and what it adds to a call shows
# below about 0.2 ms (a kernel alone took half the time of `mul!` for 512×512×512 on an M2
# Max, and a third of it for 256×256×256), so products of fewer than `QUICK` multiplications
# are timed here whatever else times them. Keep this in step with the shapes of those suites.
const QUICK = 2^28
const ELSEWHERE = Set{Tuple{Int,Int,Int,Char,Char}}()
elsewhere(shapes; tA = 'N', tB = 'N') = union!(ELSEWHERE, ((M, N, K, tA, tB) for (M, N, K) in shapes))
# (the sweep, trans and valid suites of `tiles.jl`)
elsewhere(((n, n, n) for n in (256, 512, 1024, 1536, 2048, 3000, 4096)))
elsewhere(((M, N, 4096) for M in (4096, 16384) for N in (8, 16, 32, 64, 128)))
elsewhere(((8192, 24, 4096), (8192, 48, 4096), (12000, 40, 3000), (64, 16384, 4096), (20, 20000, 2000),
           (4096, 2048, 4096), (2048, 4096, 1024)))
for (tA, tB) in (('T', 'N'), ('N', 'T'))
    elsewhere(((2048, 2048, 2048), (4096, 4096, 4096), (16384, 32, 4096), (16384, 64, 4096)); tA, tB)
end
# (its splits suite)
elsewhere(((M, N, 4096) for M in (2048, 16384) for N in (24, 40, 64)))
elsewhere(((200, 60, 30000), (100, 100, 50000), (128, 128, 16384), (256, 64, 32768), (400, 120, 20000),
           (300, 300, 12000), (60, 200, 30000), (1000, 100, 30000), (128, 128, 32768), (512, 512, 16384),
           (1024, 1024, 8192)))
for (tA, tB) in (('T', 'N'), ('N', 'T'))
    elsewhere(((128, 128, 16384), (300, 300, 12000), (1000, 100, 30000)); tA, tB)
end
# (the suites of `gemv.jl`, as matrix-vector products: N == 0)
for tA in ('N', 'T')
    elsewhere(((1024, 0, 1024), (4096, 0, 4096), (16384, 0, 16384), (65536, 0, 4096), (4096, 0, 65536),
               (256, 0, 65536), (65536, 0, 256)); tA)
end

# shape: M, N, K; N == 0 means a matrix-vector product with K columns (`tA` applies)
function compare(label, T, M, N, K; tA = 'N', tB = 'N', α = 1, β = 0, TC = T,
                 precisions = (:default,), latency = false, algs = ALGS)
    (M, N, K, tA, tB) in ELSEWHERE && M * max(N, 1) * K >= QUICK && TC === T && α == 1 && β == 0 &&
        precisions == (:default,) && !latency && return
    vec = N == 0
    verify = get(ENV, "VERIFY", "1") == "1" && M * max(N, 1) * K <= 2^33
    for round in 1:ROUNDS
        A = MtlArray(rnd(T, tA == 'N' ? (M, K) : (K, M)))
        B = MtlArray(vec ? rnd(T, (K,)) : rnd(T, tB == 'N' ? (K, N) : (N, K)))
        C0 = rnd(TC, vec ? (M,) : (M, N))
        C = MtlArray(C0)
        opA = tA == 'N' ? A : tA == 'T' ? transpose(A) : A'
        opB = vec ? B : tB == 'N' ? B : tB == 'T' ? transpose(B) : B'
        meths = [(alg, p) for alg in algs for p in precisions]
        picks = Dict(p => try
                string(Metal.auto_matmul_alg(C, tA, vec ? 'N' : tB, A, B, α, β, p === :relaxed))
            catch
                "?"
            end for p in precisions)
        aborts(alg) = alg in (:MPSGraph, :auto) && vec && APPLE10 && T === Float32 && M >= 65536
        call(alg, precision) = @with(Metal.matmul_alg => alg, Metal.matmul_precision => precision,
                                     mul!(C, opA, opB, α, β))
        warm = [m for m in meths if !aborts(first(m))]
        # Check the results before anything is timed, rather than each right before its timing:
        # after the product on the CPU, the timings of quick products were up to several times
        # slower (on an M2 Max, 39% of those under 0.5 ms differed by over 1.2x between rounds).
        errs = Dict{eltype(meths),Float64}()
        if verify && round == 1
            for m in warm
                try
                    copyto!(C, C0); call(m...); Metal.synchronize()
                    errs[m] = relerr(C, A, vec ? reshape(B, :, 1) : B, α, β, tA, tB,
                                     vec ? reshape(C0, :, 1) : C0)
                catch
                end
            end
        end
        # compile everything, then keep the GPU busy so its clocks are up before measuring, in
        # bursts of calls as the timed samples are: one call at a time leaves it mostly idle
        # for quick products, which then stayed slower in the round that checked the results
        for m in warm; try call(m...) catch end; end
        Metal.synchronize()
        t0 = time()
        while !isempty(warm) && time() - t0 < 0.3
            try
                for _ in 1:16; call(first(warm)...); end
            catch
            end
            Metal.synchronize()
        end
        for (alg, precision) in shuffle(meths)
            if aborts(alg)
                println("SKIP,$alg,$T,$M,$N,$K"); continue
            end
            try
                f = () -> call(alg, precision)
                cool_down(() -> (f(); Metal.synchronize()))
                before = conditions()
                err = get(errs, (alg, precision), NaN)
                w = latency ? lat_ms(f) : wall_ms(f)
                @printf("M,%s,%s,%d,%s,%s,%d,%d,%d,%c,%c,%g,%g,%s,%s,%.5f,%.3g,%s,%s,%s\n", HOST, label,
                        round, T, TC, M, N, K, tA, tB, α, β, alg, precision, w, err, picks[precision],
                        conditions(before)...)
            catch e
                println("ERR,$alg,$T,$M,$N,$K,", replace(sprint(showerror, e)[1:min(end, 300)], '\n' => ' '))
            end
            flush(stdout)
        end
        A = B = C = nothing; GC.gc(false)
    end
end

suite = ARGS[1]
println("# host=$HOST device=$(Metal.device().name) arch=$(Metal.device().architecture.name) cores=$(Metal.num_gpu_cores()) family=$(Metal.gemm_tensor_family()) macos=$(Metal.macos_version()) load=$(Sys.loadavg()) suite=$suite algs=$ALGS")

const SQUARES = (64, 128, 256, 512, 1024, 1536, 2048, 3000, 4096)
const SHAPES = ((16384, 32, 4096), (12000, 40, 3000), (4096, 64, 4096), (1024, 256, 4096),
                (64, 16384, 4096), (20, 20000, 2000), (4096, 2048, 4096), (2048, 4096, 1024),
                (1000, 300, 777), (8192, 8192, 512), (64, 64, 65536), (128, 128, 32768),
                (256, 256, 16384), (512, 512, 16384), (1024, 1024, 8192), (700, 900, 10000))
const MATVEC = ((1024, 1024), (4096, 4096), (16384, 16384), (65536, 4096), (4096, 65536),
                (256, 65536), (65536, 256))

if suite == "squares"
    T = eval(Symbol(get(ENV, "T", "Float32")))
    for n in SQUARES
        compare("square", T, n, n, n; latency = n <= 256)
        n <= 256 && compare("square_tput", T, n, n, n)
    end
elseif suite == "shapes"
    T = eval(Symbol(get(ENV, "T", "Float32")))
    for (M, N, K) in SHAPES
        compare("shape", T, M, N, K)
    end
elseif suite == "trans"
    T = eval(Symbol(get(ENV, "T", "Float32")))
    for (tA, tB) in (('T', 'N'), ('N', 'T'), ('T', 'T'))
        compare("trans", T, 2048, 2048, 2048; tA, tB)
        compare("trans", T, 1000, 300, 777; tA, tB)
    end
    compare("trans", T, 4096, 4096, 4096; tA = 'T')
    compare("trans", T, 16384, 64, 4096; tA = 'T')
    compare("trans", T, 200, 60, 30000; tA = 'T')
    compare("alphabeta", T, 2048, 2048, 2048; α = 2, β = 0.5)
    compare("alphabeta", T, 1024, 1024, 1024; β = 1)
    compare("alphabeta", T, 64, 64, 65536; α = 2, β = 0.5)
    compare("alphabeta", T, 256, 256, 256; α = 2, β = 0.5, latency = true)
elseif suite == "matvec"
    T = eval(Symbol(get(ENV, "T", "Float32")))
    for (M, K) in MATVEC, tA in ('N', 'T')
        compare("matvec", T, M, 0, K; tA)
    end
    compare("matvec_lat", T, 256, 0, 256; latency = true)
    compare("matvec_lat", T, 256, 0, 256; tA = 'T', latency = true)
    compare("matvec_ab", T, 4096, 0, 4096; α = 2, β = 0.5)
elseif suite == "mixed"
    # Float16 inputs into a Float32 output
    for n in (256, 1024, 2048, 4096)
        compare("mixed", Float16, n, n, n; TC = Float32, latency = n <= 256)
    end
    compare("mixed", Float16, 4096, 0, 4096; TC = Float32)
    compare("mixed", Float16, 4096, 0, 4096; TC = Float32, tA = 'T')
elseif suite == "relaxed"
    for n in (256, 512, 1024, 2048, 3000, 4096)
        compare("relaxed", Float32, n, n, n; precisions = (:relaxed,))
    end
    for (M, N, K) in ((16384, 32, 4096), (4096, 64, 4096), (1024, 256, 4096), (64, 16384, 4096),
                      (4096, 2048, 4096), (8192, 8192, 512), (512, 512, 16384), (1024, 1024, 8192))
        compare("relaxed", Float32, M, N, K; precisions = (:relaxed,))
    end
    compare("relaxed", Float32, 2048, 2048, 2048; tA = 'T', precisions = (:relaxed,))
    compare("relaxed", Float32, 2048, 2048, 2048; α = 2, β = 0.5, precisions = (:relaxed,))
elseif suite == "fewcols"
    T = eval(Symbol(get(ENV, "T", "Float32")))
    for M in (2048, 4096, 8192, 16384), K in (1024, 4096), N in (1, 8, 16, 24, 32, 40, 48, 64, 96, 128)
        compare("fewcols", T, M, N, K)
    end
    for M in (4096, 16384), N in (16, 32, 64)
        compare("fewcols", T, M, N, 4096; tA = 'T')
        compare("fewcols", T, M, N, 4096; tB = 'T')
    end
elseif suite == "relaxedregion"
    for n in (128, 256, 384, 512)
        compare("relaxed_lat", Float32, n, n, n; precisions = (:relaxed,), latency = true)
    end
    for small in (64, 128, 256, 512, 1024, 2048), big in (2048, 4096), r in (0.25, 1, 2, 4, 8)
        K = round(Int, r * big)
        compare("relaxedregion", Float32, small, big, K; precisions = (:relaxed,))
        small < big && compare("relaxedregion", Float32, big, small, K; precisions = (:relaxed,))
    end
elseif suite == "longk"
    T = eval(Symbol(get(ENV, "T", "Float32")))
    for (M, N, K) in ((200, 60, 30000), (100, 100, 50000), (128, 128, 16384), (256, 64, 32768),
                      (400, 120, 20000), (300, 300, 12000), (60, 200, 30000), (1000, 100, 30000))
        for (tA, tB) in (('N', 'N'), ('T', 'N'), ('N', 'T'))
            compare("longk", T, M, N, K; tA, tB)
        end
    end
else
    error("unknown suite $suite")
end
