# Tile sweep of the shipped tensor kernel over fresh allocations.
#   julia --project tiles.jl SUITE      (env T=Float32|Float16, ROUNDS=3, REPS=5, VERIFY=1, SHAPES=filter substring)
# Prints `S,suite,T,M,N,K,tA,tB,round,tile,wall_ms,ncalls,relerr,thermal,low_power`.
# `relerr` is the error of the result, and `thermal` and `low_power` are the conditions that
# the row was timed in.
# The methods of a product are checked and timed as `common.jl` has it, which is also where
# `relerr` and the conditions are from.
include(joinpath(@__DIR__, "common.jl"))

const TILES = [(16, 16), (16, 32), (32, 16), (32, 32), (32, 64), (64, 32), (64, 16), (16, 64),
               (32, 8), (64, 8), (16, 8), (8, 16), (8, 32), (8, 64)]

# old (shipped) rule and the candidates; extra methods by name
function measure(suite, M, N, K; tA = 'N', tB = 'N', tiles = TILES, extra = Pair{String,Function}[])
    label = "$(M)x$(N)x$(K)$(tA)$(tB)"
    selected(label) || return
    slow = Set{String}()
    println("# shape $label load=$(round(Sys.loadavg()[1], digits=2))")
    for rnd in 1:ROUNDS
        A = MtlArray(random(T, tA == 'N' ? (M, K) : (K, M)))
        B = MtlArray(random(T, tB == 'N' ? (K, N) : (N, K)))
        C = MtlArray(random(T, (M, N)))
        meths = Pair{String,Function}[]
        for (tm, tn) in tiles
            push!(meths, "$(tm)x$(tn)" => () -> Metal.gemm_tensor!(C, A, B, true, false, tA, tB; tile_m = tm, tile_n = tn))
        end
        for (name, mk) in extra
            push!(meths, name => mk(C, A, B, tA, tB))
        end
        errs = checked(rnd, M * N * K) ? check(meths, C, reference(A, B, tA, tB)) : Dict()
        times = time_methods(meths; errs, slow, product = "$T,$M,$N,$K") do name, (w, nc), err, conds
            @printf("S,%s,%s,%d,%d,%d,%c,%c,%d,%s,%.4f,%d,%.3g,%s,%s\n", suite, T, M, N, K,
                    tA, tB, rnd, name, w, nc, err, conds...)
        end
        rnd == 1 && !isempty(tiles) && prune!(slow, times)
        A = B = C = nothing; GC.gc(false)
    end
end

suite = ARGS[1]
header(suite)

if suite == "sweep"
    for n in (256, 384, 512, 768, 1000, 1024, 1536, 2048, 3000, 4096)
        measure(suite, n, n, n)
    end
    for (M, N, K) in ((4096, 2048, 4096), (2048, 4096, 1024), (4096, 4096, 256), (8192, 1024, 2048),
                      (1024, 8192, 2048), (2000, 3000, 1000))
        measure(suite, M, N, K)
    end
    for M in (4096, 16384), N in (8, 16, 32, 64, 128)
        measure(suite, M, N, 4096)
    end
    for (M, N) in ((8192, 24), (8192, 48), (8192, 100), (8192, 256))
        measure(suite, M, N, 4096)
    end
    for M in (8, 16, 32, 64, 128), N in (4096, 16384)
        measure(suite, M, N, 4096)
    end
    for (M, N) in ((24, 8192), (100, 8192), (256, 8192))
        measure(suite, M, N, 4096)
    end
    for (M, N, K) in ((4096, 1, 4096), (16384, 1, 16384), (65536, 1, 4096), (16384, 2, 4096),
                      (16384, 4, 4096), (8192, 6, 8192))
        measure(suite, M, N, K)
    end
    measure(suite, 2048, 2048, 2048; tA = 'T')
    measure(suite, 16384, 32, 4096; tA = 'T')
elseif suite == "trans"
    shapes = [(1024, 1024, 1024), (2048, 2048, 2048), (4096, 4096, 4096), (4096, 2048, 4096),
              (16384, 8, 4096), (16384, 32, 4096), (16384, 64, 4096), (16384, 128, 4096),
              (8192, 100, 4096), (8, 16384, 4096), (64, 16384, 4096), (128, 16384, 4096),
              (16384, 1, 16384), (65536, 1, 4096)]
    for (tA, tB) in (('T', 'N'), ('N', 'T')), (M, N, K) in shapes
        measure(suite, M, N, K; tA, tB)
    end
elseif suite == "valid"
    # shapes not used for tuning
    for n in (640, 1500, 2500, 3500)
        measure(suite, n, n, n)
    end
    for (M, N, K) in ((6000, 1500, 2000), (1500, 6000, 2000), (5000, 5000, 512), (2048, 768, 3072),
                      (12000, 40, 3000), (6000, 72, 6000), (20000, 20, 2000), (10000, 160, 2000),
                      (3000, 200, 3000), (40, 12000, 3000), (20, 20000, 2000), (12, 8192, 8192),
                      (160, 10000, 2000), (30000, 1, 3000), (10000, 3, 10000), (6000, 12, 6000),
                      (2000, 2000, 2000), (24000, 48, 2048))
        measure(suite, M, N, K)
    end
    measure(suite, 3000, 3000, 3000; tA = 'T')
    measure(suite, 12000, 40, 3000; tA = 'T')
    measure(suite, 3000, 3000, 3000; tB = 'T')
    measure(suite, 40, 12000, 3000; tB = 'T')
elseif suite == "ab"
    # shipped rule (explicit tiles) against the new selection (tile_m = tile_n = 0)
    function oldtiles(M, N)
        area = M * N
        tm = (area >= 512 * 512 && M >= 64) ? 32 : 16
        tn = (area >= 2048 * 2048 && N >= 64) ? 32 : N <= 8 ? 8 : 16
        (tm, tn)
    end
    function ab(M, N, K; tA = 'N', tB = 'N')
        tm, tn = oldtiles(M, N)
        measure(suite, M, N, K; tA, tB, tiles = [],
                extra = ["old" => (C, A, B, tA, tB) -> () -> Metal.gemm_tensor!(C, A, B, true, false, tA, tB; tile_m = tm, tile_n = tn),
                         "new" => (C, A, B, tA, tB) -> () -> Metal.gemm_tensor!(C, A, B, true, false, tA, tB)])
    end
    for n in (1024, 2048, 3000, 4096)
        ab(n, n, n)
    end
    ab(4096, 4096, 4096; tA = 'T')
    for (M, N, K) in ((16384, 32, 4096), (4096, 64, 4096), (12000, 40, 3000), (64, 16384, 4096),
                      (20, 20000, 2000), (16384, 1, 16384))
        ab(M, N, K)
    end
    ab(16384, 64, 4096; tA = 'T')
else
    error("unknown suite $suite")
end
