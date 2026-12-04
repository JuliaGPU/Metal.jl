# Tile and split sweeps of the shipped tensor kernel over fresh allocations.
#   julia --project tiles.jl SUITE      (env T=Float32|Float16|BFloat16, ROUNDS=3, SHAPES=filter substring)
# SUITE is one of sweep, trans and valid, which time tiles for products of `T`s, and
# MPSGraph next to them; types,
# which times them for other element types and pairs of them, whatever `T`; splits, which
# times the number of slices that `gemm_tensor_splits` picks against explicit ones, and
# against MPSGraph; or joint, which times tiles and numbers of slices together for the
# products that the splits suite of the same run left the tensor kernel behind MPSGraph for,
# whatever the number of slices (env JOINT_MOST=30, how many of them at most).
# Prints `S,host,suite,T,M,N,K,tA,tB,round,tile,wall_ms,gpu_ms,ncalls,plan_tile,slices,thermal,low_power`,
# where `tile` is a tile or `mpsgraph`, for the splits suite `rule`, `s<slices>` or `mpsgraph`,
# and for the joint one `rule`, `mpsgraph`, or a tile with the slices that the rule gives it
# (`16x32`) or with explicit ones (`16x32.s8`); `plan_tile` and `slices` are the tile and the
# number of slices that the call ran with, whether given or selected by the rules (`-` and 0
# for MPSGraph), and `thermal` and `low_power` the conditions that the row was timed in (see
# `conditions.jl`).
# For operands of different types, `T` is `TA*TB>TC`.
# The `# shape` line before the rows of a shape has what the rules select on their own.
# Per shape and round: one fresh allocation, tiles in shuffled order. Each tile: warm-up, then
# NC calls per sample (NC chosen so a sample takes >= ~15 ms), best of REPS wall samples and
# best of REPS GPU samples (command-buffer time, union of intervals).
using Metal, Printf, Statistics, Random, BFloat16s
include(joinpath(@__DIR__, "conditions.jl"))
const HOST = "host"
const REPS = parse(Int, get(ENV, "REPS", "5"))
const ROUNDS = parse(Int, get(ENV, "ROUNDS", "3"))
const T = eval(Symbol(get(ENV, "T", "Float32")))
const FILTER = get(ENV, "SHAPES", "")

const TILES = [(16, 16), (16, 32), (32, 16), (32, 32), (32, 64), (64, 32), (64, 16), (16, 64),
               (32, 8), (64, 8), (16, 8), (8, 16), (8, 32), (8, 64)]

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

function gpu(f, nc)
    best = Inf
    for _ in 1:REPS
        p = Metal.@profile begin
            for _ in 1:nc; f(); end
        end
        d = p.device
        isempty(d.start) && return NaN
        iv = sort(collect(zip(d.start, d.stop)))
        tot = 0.0; cs, ce = iv[1]
        for (s, e) in iv[2:end]
            if s > ce; tot += ce - cs; cs, ce = s, e; else; ce = max(ce, e); end
        end
        tot += ce - cs
        best = min(best, tot)
    end
    best / nc * 1e3
end

# The tile and the number of slices that `gemm_tensor!` runs an M×N×K product with, given the
# keywords `kw`: its rules select the tile sides and the slices that aren't given. `narrow`
# says that both inputs take at most 2 bytes per element, as `gemm_tensor!` tells its rules.
function plan(M, N, K, tA, narrow; kw...)
    p = Metal.gemm_tensor_plan(M, N, K; family = Metal.gemm_tensor_family(),
                               tier = Metal.gemm_tensor_tier(), cores = Metal.gemm_tensor_cores(),
                               narrow, trA = tA != 'N', kw...)
    return "$(p.tile[1])x$(p.tile[2])", p.slices
end

# signed values, whole ones for the integer types
random(::Type{E}, dims) where {E} =
    E <: Integer ? E.(rand(E <: Unsigned ? (0:6) : (-3:3), dims)) : E.(rand(Float32, dims) .- 0.5f0)

# The tiles, and extra methods by name, as keywords of `gemm_tensor!`.
# `types` are the element types of A, B and C. With `mpsgraph`, `MPSGraphs.matmul!` is timed
# on the same operands, where it takes them: `:auto` selects between it and the kernel, and
# is scored for these products from their rows (`auto.jl` leaves them out). With `prune`, a
# tile or number of slices that takes over 3 times as long as the fastest one in the first
# round is left out of the others.
function measure(suite, M, N, K; tA = 'N', tB = 'N', tiles = TILES, extra = Pair{String,NamedTuple}[],
                 types = (T, T, T), mpsgraph = suite in ("sweep", "trans", "valid"),
                 prune = !isempty(tiles))
    label = "$(M)x$(N)x$(K)$(tA)$(tB)"
    isempty(FILTER) || occursin(FILTER, label) || return
    TA, TB, TC = types
    tname = TA === TB === TC ? "$TA" : "$(TA)*$(TB)>$(TC)"
    narrow = max(sizeof(TA), sizeof(TB)) <= 2
    slow = Set{String}()
    kws = Pair{String,NamedTuple}["$(tm)x$(tn)" => (; tile_m = tm, tile_n = tn) for (tm, tn) in tiles]
    append!(kws, extra)
    plans = Dict(name => plan(M, N, K, tA, narrow; kw...) for (name, kw) in kws)
    plans["mpsgraph"] = ("-", 0)
    rule_tile, rule_slices = plan(M, N, K, tA, narrow)
    println("# shape $label load=$(round(Sys.loadavg()[1], digits=2)) rule_tile=$rule_tile rule_slices=$rule_slices T=$tname")
    for rnd in 1:ROUNDS
        A = MtlArray(random(TA, tA == 'N' ? (M, K) : (K, M)))
        B = MtlArray(random(TB, tB == 'N' ? (K, N) : (N, K)))
        C = MtlArray(random(TC, (M, N)))
        meths = Pair{String,Function}[name => (() -> Metal.gemm_tensor!(C, A, B, true, false, tA, tB; kw...))
                                      for (name, kw) in kws]
        if mpsgraph && Metal.MPSGraphs.supports(Metal.MPSGraphs.matmul!, C, A, B, true, false; tA, tB)
            push!(meths, "mpsgraph" => () -> Metal.MPSGraphs.matmul!(C, A, B, true, false; tA, tB))
        end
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
                f(); Metal.synchronize()
                t1 = @elapsed (f(); Metal.synchronize())
                nc = clamp(round(Int, 0.015 / t1), 1, 64)
                w = wall(f, nc)
                g = gpu(f, nc)
                times[name] = w
                @printf("S,%s,%s,%s,%d,%d,%d,%c,%c,%d,%s,%.4f,%.4f,%d,%s,%d,%s,%s\n", HOST, suite, tname, M, N, K,
                        tA, tB, rnd, name, w, g, nc, plans[name]..., conditions(before)...)
            catch e
                println("ERR,$name,$tname,$M,$N,$K,", replace(sprint(showerror, e)[1:min(end, 200)], '\n' => ' '))
            end
            flush(stdout)
        end
        if rnd == 1 && prune
            # (MPSGraph may be that much faster than every tile, and is timed in every round)
            best = minimum((v for (k, v) in times if k != "mpsgraph"); init = Inf)
            for (k, v) in times
                k != "mpsgraph" && v > 3best && push!(slow, k)
            end
        end
        A = B = C = nothing; GC.gc(false)
    end
end

suite = ARGS[1]
println("# host=$HOST device=$(Metal.device().name) arch=$(Metal.device().architecture.name) cores=$(Metal.num_gpu_cores()) family=$(Metal.MTL.highest_apple_family(Metal.device())) macos=$(Metal.macos_version()) load=$(Sys.loadavg()) suite=$suite T=$T ROUNDS=$ROUNDS REPS=$REPS")
flush(stdout)

if suite == "sweep"
    for n in (256, 384, 512, 768, 1000, 1024, 1536, 2048, 3000, 4096)
        measure(suite, n, n, n)
    end
    for (M, N, K) in ((4096, 2048, 4096), (2048, 4096, 1024), (4096, 4096, 256), (8192, 1024, 2048),
                      (1024, 8192, 2048), (2000, 3000, 1000))
        measure(suite, M, N, K)
    end
    # Contractions between those of the cubes above and the long ones of the splits suite,
    # for products of up to 1024² elements: with 2-byte inputs, the M5 and M6 are fastest
    # with 32×16 tiles for the cubes and with 64×32 from a contraction of 4096, which only the
    # joint suite timed, with 6 of the tiles and for some of the products.
    for (M, N) in ((512, 512), (768, 768), (1024, 1024), (700, 900)), K in (1536, 2048, 3072, 4096)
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
    # (products with a single column run with the matrix-vector kernels, see `gemv.jl`)
    for (M, N, K) in ((16384, 2, 4096), (16384, 4, 4096), (8192, 6, 8192))
        measure(suite, M, N, K)
    end
    measure(suite, 2048, 2048, 2048; tA = 'T')
    measure(suite, 16384, 32, 4096; tA = 'T')
elseif suite == "trans"
    shapes = [(1024, 1024, 1024), (2048, 2048, 2048), (4096, 4096, 4096), (4096, 2048, 4096),
              (16384, 8, 4096), (16384, 32, 4096), (16384, 64, 4096), (16384, 128, 4096),
              (8192, 100, 4096), (8, 16384, 4096), (64, 16384, 4096), (128, 16384, 4096)]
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
                      (160, 10000, 2000), (10000, 3, 10000), (6000, 12, 6000),
                      (2000, 2000, 2000), (24000, 48, 2048))
        measure(suite, M, N, K)
    end
    measure(suite, 3000, 3000, 3000; tA = 'T')
    measure(suite, 12000, 40, 3000; tA = 'T')
    measure(suite, 3000, 3000, 3000; tB = 'T')
    measure(suite, 40, 12000, 3000; tB = 'T')
elseif suite == "types"
    # Which rules does an element type belong with? The rules know `Float32` and `Float16`, and
    # treat inputs of at most 2 bytes like the latter and any other like the former. This times
    # the tiles for a few shapes of each kind with types and pairs that weren't measured, next
    # to those two, to see whose ranking of the tiles they follow.
    for types in ((Float32, Float32, Float32), (Float16, Float16, Float16),
                  (BFloat16, BFloat16, BFloat16), (Int8, Int8, Int32),
                  (Float16, Int8, Float16), (Float32, Float16, Float32), (Float32, Int8, Float32))
        # (matmul2d takes `BFloat16` from macOS 26.1)
        if !Metal.gemm_tensor_eltype(types...)
            println("SKIP,", join(types, ','))
            continue
        end
        for n in (512, 1024, 2048, 4096)
            measure(suite, n, n, n; types)
        end
        for (M, N, K) in ((16384, 32, 4096), (4096, 64, 4096), (8192, 8, 4096), (32, 16384, 4096),
                          (64, 4096, 4096), (256, 256, 16384), (512, 512, 16384))
            measure(suite, M, N, K; types)
        end
        measure(suite, 2048, 2048, 2048; tA = 'T', types)
        # (single columns of floats run with the matrix-vector kernels, see `gemv.jl`)
        if !Metal.gemm_simd_eltype(types...)
            measure(suite, 16384, 1, 16384; types)
            measure(suite, 65536, 1, 4096; types)
        end
    end
elseif suite == "splits"
    # the number of slices of the contraction: the rule's pick (splits = 0) against explicit
    # ones, with the tile left to the rule, and against MPSGraph, to see whether another
    # number of slices makes up for what the tensor kernel is behind it
    function sp(M, N, K; tA = 'N', tB = 'N')
        # (the rule's pick is often not a power of two, and it stops at 32 slices of 512)
        extra = Pair{String,NamedTuple}["rule" => (;)]
        for s in (1, 2, 3, 4, 6, 8, 12, 16, 24, 32, 64)
            K ÷ s >= 128 && (s <= 32 || K >= 20000) && push!(extra, "s$s" => (; splits = s))
        end
        measure(suite, M, N, K; tA, tB, tiles = [], extra, mpsgraph = true)
    end
    # few threadgroups: how many slices fill the GPU, and how short they may get. On an M2
    # Max the rule leaves 333×222 whole, where 4 to 16 slices are 1.3-1.9× faster, but is
    # right about 256² and 384²: hence the sizes around it, with and without partial tiles.
    for (M, N) in ((64, 64), (128, 128), (256, 256), (384, 384), (512, 128), (128, 512), (333, 222),
                   (320, 224), (250, 250), (300, 300), (400, 120)),
            K in (2048, 8192, 32768)
        sp(M, N, K)
    end
    # enough threadgroups, long contraction: the 512²-1024², K >= 8192 band and its edges.
    # On the M2 Max, 1536² and 2048×1024 above the band are 1.2-1.3× faster in 4 slices at
    # K = 16384, and 1024²×8192 inside it 1.1× faster whole.
    for (M, N) in ((512, 512), (768, 768), (1024, 1024), (1280, 1280), (1536, 1536), (2048, 1024),
                   (2048, 2048), (700, 900)),
            K in (4096, 8192, 16384)
        sp(M, N, K)
    end
    for (M, N) in ((512, 512), (768, 768), (1024, 1024))
        sp(M, N, 12288)
    end
    for (tA, tB) in (('T', 'N'), ('N', 'T'))
        sp(128, 128, 16384; tA, tB)
        sp(512, 512, 16384; tA, tB)
    end
    # Where the tensor kernel is furthest behind MPSGraph with the rule's slices, in `auto.jl`
    # (up to 2.1× on an M2 Max): the long contractions of its `longk` suite, and products with
    # few columns of its `fewcols` one.
    for (M, N, K) in ((200, 60, 30000), (100, 100, 50000), (128, 128, 16384), (256, 64, 32768),
                      (400, 120, 20000), (300, 300, 12000), (60, 200, 30000), (1000, 100, 30000))
        sp(M, N, K)
    end
    for (tA, tB) in (('T', 'N'), ('N', 'T'))
        sp(300, 300, 12000; tA, tB)
        sp(1000, 100, 30000; tA, tB)
    end
    for M in (2048, 16384), N in (24, 40, 64)
        sp(M, N, 4096)
    end
elseif suite == "joint"
    # Tiles and numbers of slices together. The splits suite times the slices with the tile
    # that the rule selects only, and the other suites the tiles with the slices that the rule
    # gives them, and hardly any with a long contraction. This times both for the products of
    # the splits suite where the tensor kernel stays over 10% behind MPSGraph with the fastest
    # number of slices, to see whether another tile makes up for that. Which products those
    # are differs from one GPU to the next (an M1 has twice as many as an M2 Max, and other
    # ones), so they are taken from what the splits suite of the same run timed for this
    # element type: `splits-T.csv` in `ENV["OUTDIR"]`, which `run.jl` sets, and by default in
    # `out/` next to this file. The furthest behind go first, and no more than JOINT_MOST are
    # timed. The tiles are the ones that the rule selects most for these products.
    function jt(M, N, K; tA = 'N', tB = 'N')
        extra = Pair{String,NamedTuple}["rule" => (;)]
        for (tm, tn) in ((16, 16), (32, 16), (16, 32), (32, 32), (16, 64), (64, 32))
            push!(extra, "$(tm)x$(tn)" => (; tile_m = tm, tile_n = tn))
            for s in (4, 8, 16, 32)
                K ÷ s >= 128 && push!(extra, "$(tm)x$(tn).s$s" => (; tile_m = tm, tile_n = tn, splits = s))
            end
        end
        measure(suite, M, N, K; tA, tB, tiles = [], extra, mpsgraph = true, prune = true)
    end
    # The products of the splits results in `csv` that timed MPSGraph, each with how far the
    # tensor kernel is behind it with its fastest number of slices, by the median wall times
    # over the rounds; furthest behind first.
    function behind_mpsgraph(csv)
        times = Dict{Vector{String},Dict{String,Vector{Float64}}}()
        for line in eachline(csv)
            f = String.(split(line, ','))
            f[1] == "S" && f[4] == "$T" || continue
            push!(get!(get!(times, f[5:9], Dict{String,Vector{Float64}}()), f[11], Float64[]), parse(Float64, f[12]))
        end
        behind = [(minimum(median(v) for (m, v) in ms if m != "mpsgraph") / median(ms["mpsgraph"]), p)
                  for (p, ms) in times if haskey(ms, "mpsgraph") && length(ms) > 1]
        return sort!(behind; rev = true)
    end
    csv = joinpath(get(ENV, "OUTDIR", joinpath(@__DIR__, "out")), "splits-$T.csv")
    isfile(csv) ||
        error("the joint suite takes its products from the results of the splits suite, and there are none at $csv; run that suite first, as in `julia perf/tuning/run.jl splits tiles-joint`")
    occursin("arch=$(Metal.device().architecture.name) ", readline(csv)) ||
        error("the results of the splits suite at $csv are of another GPU")
    products = behind_mpsgraph(csv)
    most = parse(Int, get(ENV, "JOINT_MOST", "30"))
    late = first(filter(p -> first(p) > 1.1, products), most)
    println("# joint: the tensor kernel stays over 10% behind MPSGraph for $(count(p -> first(p) > 1.1, products)) of the $(length(products)) products of $(basename(csv)); timing the $(length(late)) furthest behind")
    for (_, (M, N, K, tA, tB)) in late
        jt(parse(Int, M), parse(Int, N), parse(Int, K); tA = only(tA), tB = only(tB))
    end
else
    error("unknown suite $suite")
end
