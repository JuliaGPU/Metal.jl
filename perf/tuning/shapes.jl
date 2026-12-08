# The products that the suites of `tiles.jl` and `gemv.jl` time. They are here, and not in
# those scripts, for `auto.jl`: it leaves out the products that they time next to MPSGraph (see
# `ELSEWHERE` there), and takes which those are from the same lists as they do.

# The products of the sweep, trans, valid and splits suites of `tiles.jl`, each as
# `(M, N, K, tA, tB)`, in the order that they are timed in.
function tile_shapes(suite)
    shapes = Tuple{Int,Int,Int,Char,Char}[]
    add(M, N, K; tA = 'N', tB = 'N') = push!(shapes, (M, N, K, tA, tB))
    if suite == "sweep"
        for n in (256, 384, 512, 768, 1000, 1024, 1536, 2048, 3000, 4096)
            add(n, n, n)
        end
        for (M, N, K) in ((4096, 2048, 4096), (2048, 4096, 1024), (4096, 4096, 256), (8192, 1024, 2048),
                          (1024, 8192, 2048), (2000, 3000, 1000))
            add(M, N, K)
        end
        # Contractions between those of the cubes above and the long ones of the splits suite,
        # for products of up to 1024² elements: with 2-byte inputs, the M5 and M6 are fastest
        # with 32×16 tiles for the cubes and with 64×32 from a contraction of 4096, which only the
        # joint suite timed, with 6 of the tiles and for some of the products.
        for (M, N) in ((512, 512), (768, 768), (1024, 1024), (700, 900)), K in (1536, 2048, 3072, 4096)
            add(M, N, K)
        end
        for M in (4096, 16384), N in (8, 16, 32, 64, 128)
            add(M, N, 4096)
        end
        for (M, N) in ((8192, 24), (8192, 48), (8192, 100), (8192, 256))
            add(M, N, 4096)
        end
        # (either side of the 256 columns up to which the rules take a product for one with few)
        for N in (192, 320, 384)
            add(8192, N, 4096)
        end
        for M in (8, 16, 32, 64, 128), N in (4096, 16384)
            add(M, N, 4096)
        end
        for (M, N) in ((24, 8192), (100, 8192), (256, 8192))
            add(M, N, 4096)
        end
        # (and of the 256 rows)
        for M in (192, 320, 384)
            add(M, 8192, 4096)
        end
        # (products with a single column run with the matrix-vector kernels, see `gemv.jl`)
        for (M, N, K) in ((16384, 2, 4096), (16384, 4, 4096), (8192, 6, 8192))
            add(M, N, K)
        end
    elseif suite == "trans"
        products = [(1024, 1024, 1024), (2048, 2048, 2048), (4096, 4096, 4096), (4096, 2048, 4096),
                    (16384, 8, 4096), (16384, 32, 4096), (16384, 64, 4096), (16384, 128, 4096),
                    (8192, 100, 4096), (8, 16384, 4096), (64, 16384, 4096), (128, 16384, 4096)]
        for (tA, tB) in (('T', 'N'), ('N', 'T')), (M, N, K) in products
            add(M, N, K; tA, tB)
        end
    elseif suite == "valid"
        # shapes not used for tuning
        for n in (640, 1500, 2500, 3500)
            add(n, n, n)
        end
        for (M, N, K) in ((6000, 1500, 2000), (1500, 6000, 2000), (5000, 5000, 512), (2048, 768, 3072),
                          (12000, 40, 3000), (6000, 72, 6000), (20000, 20, 2000), (10000, 160, 2000),
                          (3000, 200, 3000), (40, 12000, 3000), (20, 20000, 2000), (12, 8192, 8192),
                          (160, 10000, 2000), (10000, 3, 10000), (6000, 12, 6000),
                          (2000, 2000, 2000), (24000, 48, 2048))
            add(M, N, K)
        end
        add(3000, 3000, 3000; tA = 'T')
        add(12000, 40, 3000; tA = 'T')
        add(3000, 3000, 3000; tB = 'T')
        add(40, 12000, 3000; tB = 'T')
    elseif suite == "splits"
        # few threadgroups: how many slices fill the GPU, and how short they may get. On an M2
        # Max the rule leaves 333×222 whole, where 4 to 16 slices are 1.3-1.9× faster, but is
        # right about 256² and 384²: hence the sizes around it, with and without partial tiles.
        for (M, N) in ((64, 64), (128, 128), (256, 256), (384, 384), (512, 128), (128, 512), (333, 222),
                       (320, 224), (250, 250), (300, 300), (400, 120)),
                K in (2048, 8192, 32768)
            add(M, N, K)
        end
        # enough threadgroups, long contraction: the 512²-1024², K >= 8192 band and its edges.
        # On the M2 Max, 1536² and 2048×1024 above the band are 1.2-1.3× faster in 4 slices at
        # K = 16384, and 1024²×8192 inside it 1.1× faster whole.
        for (M, N) in ((512, 512), (768, 768), (1024, 1024), (1280, 1280), (1536, 1536), (2048, 1024),
                       (2048, 2048), (700, 900)),
                K in (4096, 8192, 16384)
            add(M, N, K)
        end
        for (M, N) in ((512, 512), (768, 768), (1024, 1024))
            add(M, N, 12288)
        end
        for (tA, tB) in (('T', 'N'), ('N', 'T'))
            add(128, 128, 16384; tA, tB)
            add(512, 512, 16384; tA, tB)
        end
        # Where the tensor kernel is furthest behind MPSGraph with the rule's slices, in `auto.jl`
        # (up to 2.1× on an M2 Max): the long contractions of its `longk` suite, and products with
        # few columns of its `fewcols` one.
        for (M, N, K) in ((200, 60, 30000), (100, 100, 50000), (128, 128, 16384), (256, 64, 32768),
                          (400, 120, 20000), (300, 300, 12000), (60, 200, 30000), (1000, 100, 30000))
            add(M, N, K)
        end
        for (tA, tB) in (('T', 'N'), ('N', 'T'))
            add(300, 300, 12000; tA, tB)
            add(1000, 100, 30000; tA, tB)
        end
        for M in (2048, 16384), N in (24, 40, 64)
            add(M, N, 4096)
        end
        # Thresholds of the rules that nothing else is timed close to on both sides: the 64²
        # elements from which `:auto` takes a long contraction to MPSGraph (64×64 and 128×128
        # are above), and the contraction of 8192 from which one is split for its length.
        for (M, N) in ((64, 96), (96, 96)), K in (8192, 32768)
            add(M, N, K)
        end
        for (M, N) in ((256, 256), (512, 512), (1024, 1024), (2048, 1024))
            add(M, N, 6144)
        end
    else
        error("the $suite suite has no list of shapes")
    end
    return shapes
end

# the shapes of the benchmarks of the kernels, in both suites
const GENERAL = ((1024, 1024), (4096, 4096), (16384, 16384), (65536, 4096), (4096, 65536),
                 (256, 65536), (65536, 256))

# The products of the suites of `gemv.jl`, each as `(tA, M, K, tensor)`, where `tensor` says
# to also time the tensor kernel with explicit tiles and numbers of slices.
function gemv_shapes(suite)
    shapes = Tuple{Char,Int,Int,Bool}[]
    add(tA, M, K; tensor = false) = push!(shapes, (tA, M, K, tensor))
    if suite == "n"
        # Few rows: on an M2 Max the kernel is slower than the GEMM one it replaced below about
        # 1500 rows of a matrix of 2^24 elements (1×2^24 6.7×, 256×65536 2.3×), with any of its
        # parameters, and a row count to fall back below may depend on the size.
        for M in (1, 16, 64, 512, 1024, 1536, 2048)
            add('N', M, 2^24 ÷ M; tensor = true)
        end
        for M in (1, 16, 64, 256)
            add('N', M, 2^20 ÷ M; tensor = true)
        end
        # A single row around the length of x from which it goes to the reductions as a dot
        # product (`Metal.gemv_as_dot`), where the kernel and the `dot` method cross.
        for K in (4096, 16384, 65536)
            add('N', 1, K)
        end
        # rows that don't fill the last thread's
        for (M, K) in ((4097, 4096), (2050, 2048), (65537, 2048))
            add('N', M, K)
        end
        for (M, K) in GENERAL
            add('N', M, K)
        end
    elseif suite == "t"
        # Short columns: with V elements per lane and all 32 lanes of a simdgroup splitting K,
        # only K/V of them have any, and on an M2 Max the kernel was slower like that than the
        # GEMM one it replaced below 64 (K = 1 3.9×, 16 2.6×). The explicit parameters include
        # the layouts with lanes side by side across the outputs.
        for K in (1, 4, 16, 32, 64, 128)
            add('T', 2^24 ÷ K, K; tensor = true)
        end
        for K in (4, 16, 64)
            add('T', 2^20 ÷ K, K; tensor = true)
        end
        # a single output, which goes to the reductions as a dot product, and three around the
        # length of x from which it does, where the kernel and the `dot` method cross
        add('T', 1, 2^24; tensor = true)
        for K in (32768, 131072, 524288)
            add('T', 1, K)
        end
        for (M, K) in GENERAL
            add('T', M, K)
        end
    else
        error("unknown suite $suite")
    end
    return shapes
end
