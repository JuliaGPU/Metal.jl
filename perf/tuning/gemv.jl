# Sweep of the launch parameters of the matrix-vector kernels over fresh allocations, next to
# the GEMM kernels that ran these products before them and to MPSGraph.
#   julia --project gemv.jl SUITE      (env T=Float32|Float16|BFloat16, ROUNDS=3, REPS=5, VERIFY=1, SHAPES=filter substring)
# SUITE is n, for `A·x`, or t, for `transpose(A)·x`.
# Prints `G,suite,T,M,K,round,method,wall_ms,ncalls,relerr,thermal,low_power` for a product
# with `M` outputs and an `x` of length `K`, where `relerr` is the error of the result (most
# of the explicit parameters are never selected, so nothing else has run the kernels with
# them), `thermal` and `low_power` are the conditions that the row was timed in, and `method`
# is one of
# - `rule`: the parameters that `gemv_config` selects, which the `# shape` line before the
#   rows of a shape has;
# - explicit ones: `R4.KT8.U4` for `gemv_n_kernel!`, `C4.V4.WC1.WK8` for `gemv_t_kernel!`
#   (`C4.V4.WC1.WK1.LC8` with lanes side by side across the outputs);
# - `dot`: the reductions of GPU arrays, which take a single output with a long x;
# - `tensor` and `simd`: the GEMM kernels, forced, and `mpsgraph`: `MPSGraphs.matvecmul!`;
# - `tensor.16x8.s32`: the tensor kernel with an explicit tile or number of slices, named by
#   the tile and the slices that it ran with, for the shapes where it is the faster kernel.
#   The `# shape` line has those that its rules select, which is what `tensor` runs with.
# The methods of a product are checked and timed as `common.jl` has it, which is also where
# `relerr` and the conditions are from.
include(joinpath(@__DIR__, "common.jl"))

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
# keywords `kw`, as a name (see `tensor_plan`).
tensor_name(tA, M, K; kw...) = join(tensor_plan(M, 1, K, tA, sizeof(T) <= 2; kw...), ".s")

# Keywords of `gemm_tensor!` to time next to its rules, by the name of their plan: tiles of
# every height, with the widths that the rules use for a single column, the 64×32 that is
# fastest for 2 to 16 columns of 2-byte inputs on the M5 and M6, and numbers of slices up to
# well past the 32 that the rule stops at. A rule that falls back to the tensor kernel
# should be set against the best that it does, not against rules for its tile and slices
# that weren't fitted to single columns.
function tensor_variants(tA, M, K)
    kws = NamedTuple[(; tile_m, tile_n) for (tile_m, tile_n) in ((8, 16), (8, 32), (16, 8), (32, 8), (64, 8), (64, 16), (64, 32))]
    append!(kws, [(; splits) for splits in (1, 8, 32, 64, 128, 256, 512, 1024, 4096) if K ÷ splits >= 128])
    variants = Dict(tensor_name(tA, M, K; kw...) => kw for kw in kws)
    delete!(variants, tensor_name(tA, M, K))
    return sort!(collect(variants); by = first)
end

function measure(suite, tA, M, K; tensor = false)
    label = "$(M)x$(K)$(tA)"
    selected(label) || return
    rule = Metal.gemv_config(tA, M, K)[3]
    rule_name = Metal.gemv_as_dot(tA, M, K) ? "dot" : tA == 'N' ? name_n(rule) : name_t(rule)
    launches = tA == 'N' ? [name_n(c) => launch_n(M, c) for c in configs_n(M, rule)] :
                           [name_t(c) => launch_t(M, c) for c in configs_t(K, rule)]
    slow = Set{String}()
    println("# shape $label load=$(round(Sys.loadavg()[1], digits=2)) rule=$rule_name tensor=$(tensor_name(tA, M, K))")
    for rnd in 1:ROUNDS
        A = MtlArray(random(T, tA == 'N' ? (M, K) : (K, M)))
        x = MtlArray(random(T, (K,))); y = MtlArray(zeros(T, M))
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
        if matvec_aborts(T, M)
            println("SKIP,mpsgraph,$T,$M,$K")
        else
            push!(meths, "mpsgraph" => () -> Metal.MPSGraphs.matvecmul!(y, A, x, 1, 0; tA))
        end
        errs = checked(rnd, M * K) ? check(meths, y, reference(A, x, tA); reset = () -> fill!(y, zero(T))) : Dict()
        times = time_methods(meths; errs, slow, product = "$T,$M,$K") do name, (w, nc), err, conds
            @printf("G,%s,%s,%d,%d,%d,%s,%.4f,%d,%.3g,%s,%s\n", suite, T, M, K, rnd, name, w,
                    nc, err, conds...)
        end
        rnd == 1 && prune!(slow, times)
        meths = op = A = x = y = ym = xm = nothing; GC.gc()
    end
end

suite = ARGS[1]
header(suite)

# (the products are in `shapes.jl`, for `auto.jl` to know them)
for (tA, M, K, tensor) in gemv_shapes(suite)
    measure(suite, tA, M, K; tensor)
end
