# End-to-end `mul!` comparison of `matmul_alg` choices on the same allocations.
# Prints `M,label,round,T,TC,M,N,K,tA,tB,α,β,alg,precision,wall_ms,relerr,thermal,low_power`,
# where `relerr` is the error of the result, and `thermal` and `low_power` are the conditions
# that the row was timed in.
# The algorithms of a product are checked and timed as `common.jl` has it, like the tiles of
# `tiles.jl`, which is also where `relerr` and the conditions are from; the latency of a quick
# product is the median of 50 single calls instead.
#   julia --project=env auto.jl SUITE [ALGS]     (ALGS: comma-separated, default native,MPSGraph;
#                                                 env T=Float32|Float16|BFloat16, ROUNDS=3, REPS=5, VERIFY=1, SHAPES=filter substring)
using Base.ScopedValues
include(joinpath(@__DIR__, "common.jl"))
const ALGS = Symbol.(split(get(ARGS, 2, "native,MPSGraph"), ','))

# shape: M, N, K; N == 0 means a matrix-vector product with K columns (`tA` applies)
function compare(label, T, M, N, K; tA = 'N', tB = 'N', α = 1, β = 0, TC = T,
                 precisions = (:default,), latency = false, algs = ALGS)
    selected("$(M)x$(N)x$(K)$(tA)$(tB)") || return
    vec = N == 0
    for round in 1:ROUNDS
        A = MtlArray(random(T, tA == 'N' ? (M, K) : (K, M)))
        B = MtlArray(vec ? random(T, (K,)) : random(T, tB == 'N' ? (K, N) : (N, K)))
        C0 = random(TC, vec ? (M,) : (M, N))
        C = MtlArray(C0)
        opA = tA == 'N' ? A : tA == 'T' ? transpose(A) : A'
        opB = vec ? B : tB == 'N' ? B : tB == 'T' ? transpose(B) : B'
        call(alg, precision) = @with(Metal.matmul_alg => alg, Metal.matmul_precision => precision,
                                     mul!(C, opA, opB, α, β))
        meths = Pair{Tuple{Symbol,Symbol},Function}[]
        for alg in algs, p in precisions
            if alg in (:MPSGraph, :auto) && vec && matvec_aborts(T, M)
                println("SKIP,$alg,$T,$M,$N,$K")
            else
                push!(meths, (alg, p) => () -> call(alg, p))
            end
        end
        errs = if checked(round, M * max(N, 1) * K)
            ref = α .* reference(A, B, tA, vec ? 'N' : tB) .+ β .* Float64.(C0)
            check(meths, C, ref; reset = () -> copyto!(C, C0))
        else
            Dict()
        end
        time_methods(meths; errs, sample = latency ? latency_ms : wall_ms, product = "$T,$M,$N,$K",
                     tag = string ∘ first) do (alg, precision), (w,), err, conds
            @printf("M,%s,%d,%s,%s,%d,%d,%d,%c,%c,%g,%g,%s,%s,%.5f,%.3g,%s,%s\n", label,
                    round, T, TC, M, N, K, tA, tB, α, β, alg, precision, w, err, conds...)
        end
        A = B = C = nothing; GC.gc(false)
    end
end

suite = ARGS[1]
header(suite, "algs=$ALGS")

const SQUARES = (64, 128, 256, 512, 1024, 1536, 2048, 3000, 4096)
const SHAPES = ((16384, 32, 4096), (12000, 40, 3000), (4096, 64, 4096), (1024, 256, 4096),
                (64, 16384, 4096), (20, 20000, 2000), (4096, 2048, 4096), (2048, 4096, 1024),
                (1000, 300, 777), (8192, 8192, 512), (64, 64, 65536), (128, 128, 32768),
                (256, 256, 16384), (512, 512, 16384), (1024, 1024, 8192), (700, 900, 10000))
const MATVEC = ((1024, 1024), (4096, 4096), (16384, 16384), (65536, 4096), (4096, 65536),
                (256, 65536), (65536, 256))

if suite == "squares"
    for n in SQUARES
        compare("square", T, n, n, n; latency = n <= 256)
        n <= 256 && compare("square_tput", T, n, n, n)
    end
elseif suite == "shapes"
    for (M, N, K) in SHAPES
        compare("shape", T, M, N, K)
    end
elseif suite == "trans"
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
    for (M, N, K) in ((200, 60, 30000), (100, 100, 50000), (128, 128, 16384), (256, 64, 32768),
                      (400, 120, 20000), (300, 300, 12000), (60, 200, 30000), (1000, 100, 30000))
        for (tA, tB) in (('N', 'N'), ('T', 'N'), ('N', 'T'))
            compare("longk", T, M, N, K; tA, tB)
        end
    end
else
    error("unknown suite $suite")
end
