# Tile and split sweeps of the shipped tensor kernel over fresh allocations.
#   julia --project tiles.jl SUITE      (env T=Float32|Float16|BFloat16, ROUNDS=3, REPS=5, VERIFY=1, SHAPES=filter substring)
# SUITE is one of sweep, trans and valid, which time tiles for products of `T`s, and
# MPSGraph next to them; types,
# which times them for other element types and pairs of them, whatever `T`; splits, which
# times the number of slices that `gemm_tensor_splits` picks against explicit ones, and
# against MPSGraph; or joint, which times tiles and numbers of slices together for the
# products that the splits suite of the same run left the tensor kernel behind MPSGraph for,
# whatever the number of slices (env JOINT_MOST=30, how many of them at most).
# Prints `S,suite,T,M,N,K,tA,tB,round,tile,wall_ms,ncalls,plan_tile,slices,relerr,thermal,low_power`,
# where `tile` is a tile or `mpsgraph`, for the splits suite `rule`, `s<slices>` or `mpsgraph`,
# and for the joint one `rule`, `mpsgraph`, or a tile with the slices that the rule gives it
# (`16x32`) or with explicit ones (`16x32.s8`); `plan_tile` and `slices` are the tile and the
# number of slices that the call ran with, whether given or selected by the rules (`-` and 0
# for MPSGraph), `relerr` the error of the result (most of the explicit tiles and numbers of
# slices are never selected, so nothing else has run the kernel with them), and `thermal` and
# `low_power` the conditions that the row was timed in.
# For operands of different types, `T` is `TA*TB>TC`.
# The `# shape` line before the rows of a shape has what the rules select on their own.
# The methods of a product are checked and timed as `common.jl` has it, which is also where
# `relerr` and the conditions are from.
include(joinpath(@__DIR__, "common.jl"))

const TILES = [(16, 16), (16, 32), (32, 16), (32, 32), (32, 64), (64, 32), (64, 16), (16, 64),
               (32, 8), (64, 8), (16, 8), (8, 16), (8, 32), (8, 64)]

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
    selected(label) || return
    TA, TB, TC = types
    tname = TA === TB === TC ? "$TA" : "$(TA)*$(TB)>$(TC)"
    narrow = max(sizeof(TA), sizeof(TB)) <= 2
    slow = Set{String}()
    kws = Pair{String,NamedTuple}["$(tm)x$(tn)" => (; tile_m = tm, tile_n = tn) for (tm, tn) in tiles]
    append!(kws, extra)
    plans = Dict(name => tensor_plan(M, N, K, tA, narrow; kw...) for (name, kw) in kws)
    plans["mpsgraph"] = ("-", 0)
    rule_tile, rule_slices = tensor_plan(M, N, K, tA, narrow)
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
        errs = checked(rnd, M * N * K) ? check(meths, C, reference(A, B, tA, tB)) : Dict()
        times = time_methods(meths; errs, slow, product = "$tname,$M,$N,$K") do name, (w, nc), err, conds
            @printf("S,%s,%s,%d,%d,%d,%c,%c,%d,%s,%.4f,%d,%s,%d,%.3g,%s,%s\n", suite, tname, M, N, K,
                    tA, tB, rnd, name, w, nc, plans[name]..., err, conds...)
        end
        rnd == 1 && prune && prune!(slow, times)
        A = B = C = nothing; GC.gc(false)
    end
end

suite = ARGS[1]
header(suite)

if suite in ("sweep", "trans", "valid")
    # (the products are in `shapes.jl`, for `auto.jl` to know them)
    for (M, N, K, tA, tB) in tile_shapes(suite)
        measure(suite, M, N, K; tA, tB)
    end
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
    for (M, N, K, tA, tB) in tile_shapes(suite)
        sp(M, N, K; tA, tB)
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
            f[1] == "S" && f[3] == "$T" || continue
            push!(get!(get!(times, f[4:8], Dict{String,Vector{Float64}}()), f[10], Float64[]), parse(Float64, f[11]))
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
