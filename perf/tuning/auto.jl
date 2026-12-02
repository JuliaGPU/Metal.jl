# End-to-end `mul!` comparison of `matmul_alg` choices on the same allocations: for each round,
# allocate operands once, run every algorithm on them in shuffled order; repeat over fresh
# allocations. Signed inputs; the first round is checked against a Float64 CPU product.
#   julia --project=env auto.jl SUITE [ALGS]     (ALGS: comma-separated, default native,MPSGraph)
using Metal, LinearAlgebra, Printf, Statistics, Random, BFloat16s
using Base.ScopedValues
const HOST = "host"
const NCALLS = parse(Int, get(ENV, "NCALLS", "20"))
const REPS = parse(Int, get(ENV, "REPS", "5"))
const ROUNDS = parse(Int, get(ENV, "ROUNDS", "3"))
const ALGS = Symbol.(split(get(ARGS, 2, "native,MPSGraph"), ','))
# MPSGraphs.matvecmul! aborts the process on the M6 for Float32 matrices with 65536 rows
const APPLE10 = Metal.gemm_tensor_family() >= 10

function wall_ms(f)
    f(); Metal.synchronize()
    ts = map(1:REPS) do _
        @elapsed begin
            for _ in 1:NCALLS; f(); end
            Metal.synchronize()
        end
    end
    return minimum(ts) / NCALLS * 1e3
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

# shape: M, N, K; N == 0 means a matrix-vector product with K columns (`tA` applies)
function compare(label, T, M, N, K; tA = 'N', tB = 'N', α = 1, β = 0, TC = T,
                 precisions = (:default,), latency = false, algs = ALGS)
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
        for (alg, precision) in shuffle(meths)
            if alg in (:MPSGraph, :auto) && vec && APPLE10 && T === Float32 && M >= 65536
                println("SKIP,$alg,$T,$M,$N,$K"); continue
            end
            try
                f = () -> @with(Metal.matmul_alg => alg, Metal.matmul_precision => precision,
                                mul!(C, opA, opB, α, β))
                err = NaN
                if verify && round == 1
                    copyto!(C, C0); f(); Metal.synchronize()
                    err = relerr(C, A, vec ? reshape(B, :, 1) : B, α, β, tA, tB,
                                 vec ? reshape(C0, :, 1) : C0)
                end
                w = latency ? lat_ms(f) : wall_ms(f)
                @printf("M,%s,%s,%d,%s,%s,%d,%d,%d,%c,%c,%g,%g,%s,%s,%.5f,%.3g\n", HOST, label,
                        round, T, TC, M, N, K, tA, tB, α, β, alg, precision, w, err)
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
