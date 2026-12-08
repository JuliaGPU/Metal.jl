# End-to-end `mul!` comparison of `matmul_alg` choices on the same allocations.
# The suites leave out the products that `tiles.jl` and `gemv.jl` time next to MPSGraph, other
# than the quick ones (see `ELSEWHERE`).
# Prints `M,label,round,T,TC,M,N,K,tA,tB,α,β,alg,precision,wall_ms,relerr,auto,thermal,low_power`,
# where `auto` is the algorithm that `:auto` selects for the product, whichever one the row
# times, `relerr` is the error of the result, and `thermal` and `low_power` are the conditions
# that the row was timed in.
# The algorithms of a product are checked and timed as `common.jl` has it, like the methods of
# `tiles.jl` and `gemv.jl`, which is also where `relerr` and the conditions are from; the
# latency of a quick product is the median of 50 single calls instead.
#   julia --project=env auto.jl SUITE [ALGS]     (ALGS: comma-separated, default native,MPSGraph;
#                                                 env T=Float32|Float16|BFloat16, ROUNDS=3, REPS=5, VERIFY=1, SHAPES=filter substring)
using Base.ScopedValues
include(joinpath(@__DIR__, "common.jl"))
const ALGS = Symbol.(split(get(ARGS, 2, "native,MPSGraph"), ','))

# The products that other suites time with MPSGraph next to the kernel that `:native` runs,
# and with every tile, number of slices or set of parameters that its rules could select:
# `:auto` is scored for them from those results, under whatever rules, so they aren't timed
# again here. That is, unless something else about the call differs: α or β, the type of the
# output, the precision, or its latency being what is timed. Nor does it hold for a quick
# product: those suites call the kernels rather than `mul!`, and what it adds to a call shows
# below about 0.2 ms (a kernel alone took half the time of `mul!` for 512×512×512 on an M2
# Max, and a third of it for 256×256×256), so products of fewer than `QUICK` multiplications
# are timed here whatever else times them.
#
# The set is made from the lists that those suites take their products from (`shapes.jl`), so
# it follows them. The lists of shapes of the suites below were written without the products
# that it would leave out; the loops of the `fewcols` suite still come by some.
const QUICK = 2^28
const ELSEWHERE = Set{Tuple{Int,Int,Int,Char,Char}}()
# (the sweep, trans, valid and splits suites of `tiles.jl`)
for suite in ("sweep", "trans", "valid", "splits")
    union!(ELSEWHERE, tile_shapes(suite))
end
# (the suites of `gemv.jl`, as matrix-vector products: N == 0)
for suite in ("n", "t"), (tA, M, K, _) in gemv_shapes(suite)
    push!(ELSEWHERE, (M, 0, K, tA, 'N'))
end

# shape: M, N, K; N == 0 means a matrix-vector product with K columns (`tA` applies)
function compare(label, T, M, N, K; tA = 'N', tB = 'N', α = 1, β = 0, TC = T,
                 precisions = (:default,), latency = false, algs = ALGS)
    (M, N, K, tA, tB) in ELSEWHERE && M * max(N, 1) * K >= QUICK && TC === T && α == 1 && β == 0 &&
        precisions == (:default,) && !latency && return
    selected("$(M)x$(N)x$(K)$(tA)$(tB)") || return
    vec = N == 0
    for round in 1:ROUNDS
        A = MtlArray(random(T, tA == 'N' ? (M, K) : (K, M)))
        B = MtlArray(vec ? random(T, (K,)) : random(T, tB == 'N' ? (K, N) : (N, K)))
        C0 = random(TC, vec ? (M,) : (M, N))
        C = MtlArray(C0)
        opA = tA == 'N' ? A : tA == 'T' ? transpose(A) : A'
        opB = vec ? B : tB == 'N' ? B : tB == 'T' ? transpose(B) : B'
        picks = Dict(p => try
                string(Metal.auto_matmul_alg(C, tA, vec ? 'N' : tB, A, B, α, β, p === :relaxed))
            catch
                "?"
            end for p in precisions)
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
            @printf("M,%s,%d,%s,%s,%d,%d,%d,%c,%c,%g,%g,%s,%s,%.5f,%.3g,%s,%s,%s\n", label,
                    round, T, TC, M, N, K, tA, tB, α, β, alg, precision, w, err, picks[precision],
                    conds...)
        end
        A = B = C = nothing; GC.gc(false)
    end
end

suite = ARGS[1]
header(suite, "algs=$ALGS")

const SQUARES = (64, 128, 256, 512)
const SHAPES = ((1024, 256, 4096), (1000, 300, 777), (8192, 8192, 512), (64, 64, 65536),
                (256, 256, 16384), (700, 900, 10000))
const MATVEC = ((1024, 1024), (4096, 4096), (256, 65536), (65536, 256))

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
        compare("trans", T, 1000, 300, 777; tA, tB)
    end
    compare("trans", T, 2048, 2048, 2048; tA = 'T', tB = 'T')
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
    # (2048³, 4096×64×4096 and 4096×2048×4096 are among the products of the relaxedregion suite)
    for n in (256, 512, 1024, 3000, 4096)
        compare("relaxed", Float32, n, n, n; precisions = (:relaxed,))
    end
    for (M, N, K) in ((16384, 32, 4096), (1024, 256, 4096), (64, 16384, 4096),
                      (8192, 8192, 512), (512, 512, 16384), (1024, 1024, 8192))
        compare("relaxed", Float32, M, N, K; precisions = (:relaxed,))
    end
    compare("relaxed", Float32, 2048, 2048, 2048; tA = 'T', precisions = (:relaxed,))
    compare("relaxed", Float32, 2048, 2048, 2048; α = 2, β = 0.5, precisions = (:relaxed,))
elseif suite == "fewcols"
    # (the larger M1 and M2 chips select by whether the columns are a multiple of 16)
    for M in (2048, 4096, 8192, 16384), K in (1024, 4096),
            N in (1, 8, 16, 20, 24, 32, 40, 48, 56, 64, 72, 96, 100, 128)
        compare("fewcols", T, M, N, K)
    end
    # (either side of the 32768 rows up to which those chips take such a product to MPSGraph)
    for M in (32768, 49152, 65536), N in (24, 32, 40)
        compare("fewcols", T, M, N, 1024)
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
    # long contractions with a transposed operand
    for (M, N, K) in ((200, 60, 30000), (100, 100, 50000), (256, 64, 32768), (400, 120, 20000),
                      (60, 200, 30000))
        for (tA, tB) in (('T', 'N'), ('N', 'T'))
            compare("longk", T, M, N, K; tA, tB)
        end
    end
else
    error("unknown suite $suite")
end
