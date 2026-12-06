# Native Julia GEMM for Metal.
#
# Two device kernels back the native matmul paths (see `src/linalg.jl`); the matmul
# algorithm `:simd`/`:tensor` forces one, while `:native`/`:auto` pick among them:
#
#  * `gemm_tensor_kernel!` is the Metal 4 fast path. It drives `tensor_ops::matmul2d`
#    over a tile decomposition. Only available on Metal4-capable devices, for the element
#    type combinations in `GEMM_TENSOR_ELTYPES`. Matrices, and views with contiguous columns
#    in increasing order, are read in place, also transposed ones; Symmetric/Hermitian
#    wrappers and other views are packed into dense copies (`gemm_tensor!`). α and β are
#    applied by the kernel itself, unless C can't be written in place or the contraction is
#    split into slices (for products with few tiles and a long one): the product, or the
#    partial products of the slices, then go to a workspace that a second kernel adds up,
#    scales and combines with C (`gemm_tensor!`).
#
#  * `gemm_simd_kernel!` is the portable fast path for `Float16`/`Float32`. It stages tiles
#    of `op(A)`/`op(B)` into threadgroup memory (bounds-checked, so any M/N/K and
#    any buffer offset are handled) and contracts them with the `simdgroup_matrix`
#    8x8 tensor primitives, accumulating in `Float32`.
#
# Operands that neither kernel supports (complex, integers, mixed eltypes) go to GPUArrays'
# generic kernels, which work for any eltype supporting `+`/`*`, any transpose, and any
# offset.
#
# Products with a single column, matrix-vector ones, are bound by memory bandwidth rather
# than compute, and `:native`/`:auto` run them with dedicated kernels (`gemv_n_kernel!` and
# `gemv_t_kernel!`) when the operands are real floats and A has contiguous columns.
#
# All honor the LinearAlgebra contract `C = α·op(A)·op(B) + β·C` with the
# operand char in {'N','T','C'} (transpose/adjoint) or {'S','s','H','h'} (the
# LinearAlgebra wrapper chars for Symmetric/Hermitian, upper/lowercase = upper/lower
# triangle stored) applied to each operand.

const MtlMatrixRangeView{T} =
    SubArray{T,2,<:MtlArray{T},<:Tuple{Vararg{Union{Base.RangeIndex,Base.ReshapedUnitRange}}}}
const MtlMatrixOperand{T} = Union{MtlMatrix{T},MtlMatrixRangeView{T}}

## device-side operand access (transpose / conjugate / symmetric gather applied)

# element (i, j) of Symmetric/Hermitian(M), reading only the stored triangle
@inline function symherm(M, i, j, ::Val{UPPER}, ::Val{HERM}) where {UPPER, HERM}
    if HERM && i == j
        x = @inbounds M[i, i]
        oftype(x, real(x))
    elseif UPPER ? (j >= i) : (j <= i)
        @inbounds M[i, j]
    else
        x = @inbounds M[j, i]
        HERM ? conj(x) : x
    end
end

# op(X)[i, j], reading the stored (possibly transposed/wrapped) matrix. used for both
# operands: A's element is op(A)[outrow, contr], B's is op(B)[contr, outcol]
@inline function opelem(X, ::Val{TX}, i, j) where {TX}
    if TX === 'N'
        @inbounds X[i, j]
    elseif TX === 'C'
        @inbounds conj(X[j, i])
    elseif TX === 'T'
        @inbounds X[j, i]
    elseif TX === 'S' || TX === 's'
        symherm(X, i, j, Val(TX === 'S'), Val(false))
    else # 'H' / 'h'
        symherm(X, i, j, Val(TX === 'H'), Val(true))
    end
end

# Metal has no Float64, so the kernels take double-precision α and β in single precision,
# as `mtl` converts Float64 values (and as the simd kernel computes anyway)
device_scalar(x::Float64) = Float32(x)
device_scalar(x::ComplexF64) = ComplexF32(x)
device_scalar(x) = x

# the length of the contraction of `op(A)·op(B)` for the operand char `tA` (see `gemm!`); the
# Symmetric/Hermitian ones are of square matrices
@inline contraction_length(tA::Char, A) = (tA === 'T' || tA === 'C') ? size(A, 1) : size(A, 2)

## fast path: simdgroup_matrix tiled kernel (Float16/Float32, F32 accumulate)

# A simdgroup matrix is an `NTuple{64, VecElement}` distributed across the lanes, so a
# scalar multiply/AXPY is a plain elementwise op on the tuple, with no intrinsic needed.
# This lets the epilogue apply α/β and store straight to device memory, avoiding a
# large `C`-sized threadgroup staging tile (which would crush occupancy).
@inline cvt(::Type{R}, m) where {R} = ntuple(i -> VecElement{R}(R(m[i].value)), Val(64))
@inline scale(m, a) = ntuple(i -> VecElement{Float32}(a * m[i].value), Val(64))
@inline axpby(m, c, a, b) = ntuple(i -> VecElement{Float32}(a * m[i].value + b * c[i].value), Val(64))

# These helpers take the accumulator/fragment tuples as arguments (rather than
# closing over reassigned locals) so the unrolled `ntuple`s stay register-resident
# instead of being boxed onto the GC-managed (and GPU-illegal) heap.
@inline load_afrag(As, sm0, ks, ::Val{TM}) where {TM} =
    ntuple(ti -> simdgroup_load(As, (sm0 + (ti - 1) * 8 + 1, ks + 1)), Val(TM))
@inline load_bfrag(Bs, sn0, ks, ::Val{TN}) where {TN} =
    ntuple(tj -> simdgroup_load(Bs, (ks + 1, sn0 + (tj - 1) * 8 + 1)), Val(TN))
@inline mma(acc, afrag, bfrag, ::Val{TM}, ::Val{TN}) where {TM, TN} =
    ntuple(Val(TM * TN)) do idx
        ti = (idx - 1) % TM + 1
        tj = (idx - 1) ÷ TM + 1
        simdgroup_multiply_accumulate(afrag[ti], bfrag[tj], acc[idx])
    end

# Whether an `R`-typed fragment assembled in registers (via `cvt`) can be written straight to
# device memory with `simdgroup_store`. Apple's frontend only ever materializes a simdgroup
# matrix through a matrix intrinsic (load / multiply / init_filled), never by assembling a
# `<64 x T>` with `insertelement`. The back-end tolerates an assembled `<64 x half>`/`<64 x
# float>` operand, but an assembled `<64 x bfloat>` stores zeros — verified on M1: Apple's own
# `init_filled`+store of `bfloat` runs correctly, while a `cvt`-assembled fragment does not. So
# `BFloat16` outputs route through the f32 scratch + scalar-convert epilogue, which stores the
# f32 accumulator (matrix provenance intact) and never assembles a bfloat fragment.
@inline simd_direct_store(::Type) = true
@inline simd_direct_store(::Type{BFloat16}) = false

# store one full (in-bounds) 8x8 fragment to C with α/β applied
@inline function store_frag!(C::MtlDeviceArray{R}, accidx, gr, gc, alpha, beta,
                              ::Val{SIMPLE}) where {R, SIMPLE}
    if SIMPLE
        simdgroup_store(cvt(R, accidx), C, (gr + 1, gc + 1))
    elseif iszero(beta)
        simdgroup_store(cvt(R, scale(accidx, alpha)), C, (gr + 1, gc + 1))
    else
        cb = simdgroup_load(C, (gr + 1, gc + 1))
        simdgroup_store(cvt(R, axpby(accidx, cvt(Float32, cb), alpha, beta)), C, (gr + 1, gc + 1))
    end
    return
end

# epilogue, kept top-level so the unrolled ntuple doesn't capture the reassigned acc.
# DIRECT=true, EDGE=false: every fragment is fully in-bounds -> direct stores, no scratch.
# DIRECT=true, EDGE=true: boundary fragments are staged through a small per-simdgroup 8x8
# scratch and written elementwise with bounds checks; fragments entirely outside C are
# skipped (`gr`/`gc` are uniform across the simdgroup, so its barrier stays uniform too).
# DIRECT=false (view destinations and eltypes `simdgroup_store` can't assemble, see
# `gemm_simd!`): every fragment that overlaps C takes the scratch path, which accesses C
# elementwise.
@inline function epilogue!(C::AbstractArray{R}, scratch, acc, bm0, sm0, bn0, sn0, M, N,
                            alpha, beta, lane, sc0, ::Val{TM}, ::Val{TN},
                            ::Val{EDGE}, ::Val{SIMPLE}, ::Val{DIRECT}) where {R, TM, TN, EDGE, SIMPLE, DIRECT}
    ntuple(Val(TM * TN)) do idx
        ti = (idx - 1) % TM; tj = (idx - 1) ÷ TM
        gr = bm0 + sm0 + ti * 8; gc = bn0 + sn0 + tj * 8
        if DIRECT && (!EDGE || (gr + 8 <= M && gc + 8 <= N))
            store_frag!(C, acc[idx], gr, gc, alpha, beta, Val(SIMPLE))
        elseif gr < M && gc < N
            simdgroup_store(acc[idx], scratch, (1, sc0 + 1))
            simdgroup_barrier(MemoryFlagThreadGroup)
            e = lane
            while e < 64
                r = e % 8; c = e ÷ 8; gi = gr + r; gj = gc + c
                if gi < M && gj < N
                    sv = @inbounds scratch[r + 1, sc0 + c + 1]
                    @inbounds C[gi + 1, gj + 1] = iszero(beta) ? R(alpha * sv) : R(alpha * sv + beta * C[gi + 1, gj + 1])
                end
                e += 32
            end
        end
        nothing
    end
    return
end

# Cooperative staging of an R×C tile of op(X) at 0-based origin (r0, c0), zero-padded
# outside the R0×C0 operand. Thread t0 of NT handles elements t0, t0+NT, ..., row-fastest
# so that consecutive threads read consecutive elements of a column. The trip count is a
# compile-time constant, so the loads are unrolled and all issued before the stores: a
# runtime-bounded loop interleaving each load with its store makes every thread wait out
# the full memory latency once per element, which dominated the kernel's run time.
@inline function tile_elem(X, ::Val{TX}, t0, r0, c0, R0, C0,
                           ::Val{R}, ::Val{NT}, j) where {TX, R, NT}
    i = t0 + (j - 1) * NT
    gr = r0 + i % R; gc = c0 + i ÷ R
    (gr < R0 && gc < C0) ? Float32(opelem(X, Val(TX), gr + 1, gc + 1)) : 0.0f0
end
@inline load_tile(X, tx, t0, r0, c0, R0, C0, ::Val{R}, ::Val{C}, ::Val{NT}) where {R, C, NT} =
    ntuple(j -> tile_elem(X, tx, t0, r0, c0, R0, C0, Val(R), Val(NT), j), Val(R * C ÷ NT))
@inline function store_tile!(Xs, v, t0, ::Val{R}, ::Val{NT}) where {R, NT}
    for j in 1:length(v)
        i = t0 + (j - 1) * NT
        @inbounds Xs[i % R + 1, i ÷ R + 1] = v[j]
    end
    return
end

# A threadgroup holds a WM×WN grid of simdgroups; each simdgroup computes a TM×TN
# grid of 8x8 output blocks (register blocking for arithmetic intensity), so the
# threadgroup covers a BM×BN = (8·TM·WM)×(8·TN·WN) tile of C. BK = 8·KB is the
# contraction tile depth. Tiles are staged in threadgroup memory as Float32 and
# accumulated in Float32.
#
# Threadgroup memory bank conflicts: Apple GPU threadgroup memory has 32 banks of 4
# bytes each. Without padding, As (BM×BK) with BM=64 has a 64-float column stride;
# 64%32=0 so all columns of each A-fragment map to the same bank (8-way conflict).
# Similarly Bs (BK×BN) with BK=8 causes 2-4-way conflicts. Adding 4-float (16-byte)
# padding to the leading dimension of each tile eliminates these conflicts.
function gemm_simd_kernel!(C, A, B, alpha::Float32, beta::Float32,
                            M, N, K, ::Val{TA}, ::Val{TB},
                            ::Val{WM}, ::Val{WN}, ::Val{TM}, ::Val{TN},
                            ::Val{KB}, ::Val{EDGE}, ::Val{SIMPLE}, ::Val{DIRECT}) where {TA, TB, WM, WN, TM, TN, KB, EDGE, SIMPLE, DIRECT}
    SGM = 8 * TM; SGN = 8 * TN                         # output region per simdgroup
    BM = WM * SGM; BN = WN * SGN; BK = 8 * KB
    nthreads = WM * WN * 32

    t0 = Int(thread_index_in_threadgroup()) - 1        # 0-based thread in threadgroup
    s0 = Int(simdgroup_index_in_threadgroup()) - 1     # 0-based simdgroup
    sm0 = (s0 % WM) * SGM                               # this simdgroup's row origin
    sn0 = (s0 ÷ WM) * SGN                               # ... col origin (in threadgroup tile)
    bm0 = (Int(threadgroup_position_in_grid().x) - 1) * BM  # 0-based row origin in C
    bn0 = (Int(threadgroup_position_in_grid().y) - 1) * BN  # 0-based col origin in C

    # 4-float (16-byte) padding per leading dimension avoids bank conflicts.
    # simdgroup_load/store use size(arr)[1] as the leading dimension, so they
    # automatically pick up the padded stride.
    As = MtlThreadGroupArray(Float32, (BM + 4, BK))
    Bs = MtlThreadGroupArray(Float32, (BK + 4, BN))
    scratch = MtlThreadGroupArray(Float32, (8 + 4, EDGE ? 8 * WM * WN : 0))

    # TM×TN accumulators (ti fastest), all zero-initialized, kept in registers
    acc = ntuple(_ -> ntuple(_ -> VecElement{Float32}(0.0f0), Val(64)), Val(TM * TN))

    kt0 = 0
    while kt0 < K
        # cooperatively stage op(A) tile (BM×BK) and op(B) tile (BK×BN)
        va = load_tile(A, Val(TA), t0, bm0, kt0, M, K, Val(BM), Val(BK), Val(nthreads))
        vb = load_tile(B, Val(TB), t0, kt0, bn0, K, N, Val(BK), Val(BN), Val(nthreads))
        store_tile!(As, va, t0, Val(BM), Val(nthreads))
        store_tile!(Bs, vb, t0, Val(BK), Val(nthreads))
        threadgroup_barrier(MemoryFlagThreadGroup)

        # contract: load TM A-fragments and TN B-fragments, reuse across TM×TN MACs
        ks = 0
        while ks < BK
            afrag = load_afrag(As, sm0, ks, Val(TM))
            bfrag = load_bfrag(Bs, sn0, ks, Val(TN))
            acc = mma(acc, afrag, bfrag, Val(TM), Val(TN))
            ks += 8
        end
        threadgroup_barrier(MemoryFlagThreadGroup)
        kt0 += BK
    end

    lane = Int(thread_index_in_simdgroup()) - 1
    epilogue!(C, scratch, acc, bm0, sm0, bn0, sn0, M, N, alpha, beta, lane, s0 * 8,
               Val(TM), Val(TN), Val(EDGE), Val(SIMPLE), Val(DIRECT))
    return
end

## tensor path: Metal 4 `tensor_ops::matmul2d` (macOS 26+, Metal4-capable devices)

# a pair of coordinates or extents of an operand, `(x, y)` for op(X), in the order of the
# matrix as it is stored: swapped for one that is stored transposed
@inline stored_pair(::Val{TR}, x, y) where {TR} = TR ? (y, x) : (x, y)

# Tiled matmul on top of `tensor_ops::matmul2d`, laid out as Apple's Metal Performance
# Primitives programming guide recommends. A threadgroup holds `GEMM_TENSOR_WM`×`GEMM_TENSOR_WN`
# simdgroups, and each simdgroup computes an SM×SN tile of `C` of its own, specialized on the
# tile shape so the matmul descriptor is a compile-time constant.
#
# The descriptor leaves K dynamic, so matmul2d loops over the contraction itself and writes
# each element of C once, rounding a narrow destination only once. Tiles at the edges of C
# are sliced to the extents that remain: matmul2d bounds-checks partial tiles against the
# extents of the tensors, so no dimension needs to be a multiple of the tile.
#
# The operands start at the first element of their matrix, with column strides `ldc`, `lda` and
# `ldb`, so views are read in place. `TRA`/`TRB` say that `A`/`B` is stored transposed, as
# `(K, M)`/`(N, K)`; matmul2d then transposes it itself, so a transposed operand needs no copy.
#
# The contraction can be split over the threadgroups along z, into slices of `KS`: those with
# z-index `z` (from 0) compute the partial product over `z·KS+1:min((z+1)·KS, K)` into the
# `z`-th of M×N matrices that follow each other in `C`, see `gemm_tensor!`. Without a
# split, `KS == K` and there is one threadgroup along z.
#
# `MODE` is what happens to the product, see `gemm_tensor_tile!`; `alpha` and `beta` are only
# used by the modes that scale. `RELAXED` lets matmul2d reduce the precision of `Float32`
# operands, see `gemm_tensor!`.
function gemm_tensor_kernel!(C::MtlDeviceArray, A::MtlDeviceArray, B::MtlDeviceArray,
                             alpha::P, beta::P, M::Int32, N::Int32, K::Int32, KS::Int32,
                             ldc::Int32, lda::Int32, ldb::Int32,
                             ::Val{SM}, ::Val{SN}, ::Val{MODE}, ::Val{TRA}, ::Val{TRB},
                             ::Val{RELAXED}) where {P, SM, SN, MODE, TRA, TRB, RELAXED}
    wm, wn = Int32(GEMM_TENSOR_WM), Int32(GEMM_TENSOR_WN)
    tgid  = threadgroup_position_in_grid_3d()
    sgid  = unsafe_trunc(Int32, simdgroup_index_in_threadgroup()) - Int32(1)
    m_off = (unsafe_trunc(Int32, tgid.x) - Int32(1)) * Int32(SM) * wm + rem(sgid, wm) * Int32(SM)
    n_off = (unsafe_trunc(Int32, tgid.y) - Int32(1)) * Int32(SN) * wn + div(sgid, wm) * Int32(SN)
    # (of a threadgroup at the edge, some simdgroups can lie outside of `C`)
    (m_off >= M || n_off >= N) && return
    tm = min(Int32(SM), M - m_off)
    tn = min(Int32(SN), N - n_off)
    z = unsafe_trunc(Int32, tgid.z) - Int32(1)
    k_off = z * KS
    tk = min(KS, K - k_off)

    tA = MtlInlineTensor(A, stored_pair(Val(TRA), M, K), (Int32(1), lda))
    tB = MtlInlineTensor(B, stored_pair(Val(TRB), K, N), (Int32(1), ldb))
    tC = MtlInlineTensor(C, (M, N * unsafe_trunc(Int32, threadgroups_per_grid().z)),
                         (Int32(1), ldc))

    mA = view(tA, stored_pair(Val(TRA), m_off + Int32(1), k_off + Int32(1)),
              stored_pair(Val(TRA), tm, tk))
    mB = view(tB, stored_pair(Val(TRB), k_off + Int32(1), n_off + Int32(1)),
              stored_pair(Val(TRB), tk, tn))
    mC = view(tC, (m_off + Int32(1), z * N + n_off + Int32(1)), (tm, tn))

    mode = MODE === :accumulate ? matmul2d_multiply_accumulate : matmul2d_multiply
    op = TensorOpsMatmul2D{matmul2d_descriptor(SM, SN; transpose_left = TRA,
                                               transpose_right = TRB, mode,
                                               relaxed_precision = RELAXED),
                           Int32(1)}()
    gemm_tensor_tile!(op, mA, mB, mC, alpha, beta, Val(MODE))
    return
end

# `out[i] = α·acc[i] + β·old[i]` for the slots of this thread that hold an element, or
# `α·acc[i]` without `old`; `out` can be `acc` or `old`, as the slots line up
@inline scaled(acc, ::Nothing, i, alpha::P, beta::P) where {P} = alpha * acc[i]
@inline scaled(acc, old, i, alpha::P, beta::P) where {P} = alpha * acc[i] + beta * convert(P, old[i])
@inline function scale_slots!(out, acc, old, alpha, beta)
    n = length(acc)
    i = Int32(1)
    while i <= n
        isassigned(acc, i) && (out[i] = scaled(acc, old, i, alpha, beta))
        i += Int32(1)
    end
    return
end

# One tile of `C`, in one of four modes:
#
#  * `:overwrite`, `C = A·B`, and `:accumulate`, `C += A·B`: matmul2d writes to `C`.
#  * `:scale`, `C = α·A·B`, and `:scale_add`, `C = α·A·B + β·C`: matmul2d writes the product
#    to a cooperative tensor, which keeps it in thread-local memory. Each thread scales its
#    share of the elements there, and adds its share of `C`, before the result is stored to
#    `C` once. This is what Apple's guide calls postfix fusion.
#
# The scaling is done in `P`, the type of `α` and `β`, and converted for the store, see
# `gemm_tensor!`.
@inline function gemm_tensor_tile!(op, mA, mB, mC::MtlInlineTensor{T}, alpha::P, beta::P,
                                   ::Val{MODE}) where {T, P, MODE}
    if MODE === :overwrite || MODE === :accumulate
        op(mA, mB, mC)
        return
    end

    acc = MtlCooperativeTensor{P}(op, mA, mB)
    op(mA, mB, acc)
    # (the result is stored from a tensor that has the element type of `C`)
    if MODE === :scale_add
        old = MtlCooperativeTensor{T}(op, mA, mB)
        copyto!(old, mC)
        out = T === P ? acc : old
        scale_slots!(out, acc, old, alpha, beta)
    else
        out = T === P ? acc : MtlCooperativeTensor{T}(op, mA, mB)
        scale_slots!(out, acc, nothing, alpha, beta)
    end
    copyto!(mC, out)
    return
end

# Element types `matmul2d` runs as (A, B, C)
const GEMM_TENSOR_ELTYPES = let s = Set{Tuple{DataType,DataType,DataType}}()
    for (TA, TB, outs) in (
            (Float16,  Float16,  (Float16, Float32)),
            (Float16,  BFloat16, (Float16, BFloat16, Float32)),
            (Float16,  Float32,  (Float32,)),
            (Float16,  Int8,     (Float16, Float32)),
            (Float16,  UInt8,    (Float16, Float32)),
            (BFloat16, Float16,  (Float16, BFloat16, Float32)),
            (BFloat16, BFloat16, (BFloat16, Float32)),
            (BFloat16, Float32,  (Float32,)),
            (BFloat16, Int8,     (BFloat16, Float32)),
            (BFloat16, UInt8,    (BFloat16, Float32)),
            (Float32,  Float16,  (Float32,)),
            (Float32,  BFloat16, (Float32,)),
            (Float32,  Float32,  (Float32,)),
            (Float32,  Int8,     (Float32,)),
            (Float32,  UInt8,    (Float32,)),
            (Int8,     Float16,  (Float16, Float32)),
            (Int8,     BFloat16, (BFloat16, Float32)),
            (Int8,     Float32,  (Float32,)),
            (Int8,     Int8,     (Int32,)),
            (UInt8,    Float16,  (Float16, Float32)),
            (UInt8,    BFloat16, (BFloat16, Float32)),
            (UInt8,    Float32,  (Float32,)),
            (UInt8,    UInt8,    (Int32,)))
        for TC in outs
            push!(s, (TA, TB, TC))
        end
    end
    s
end

@inline function gemm_tensor_eltype(TA::Type, TB::Type, TC::Type)
    typestuple = (TA, TB, TC)
    typestuple in GEMM_TENSOR_ELTYPES || return false
    # Support from the "MatMul2d data type supported" table in the MSL spec
    BFloat16 in typestuple && macos_version() < v"26.1" && return false
    UInt8 in typestuple && macos_version() < v"26.4" && return false
    return true
end

# `tensor_ops` runs only when the device advertises the Metal 4 family; gating the launch on
# it also keeps the `__tensorops_*` symbols out of modules compiled for devices where the
# validator would reject them.
@inline function tensor_matmul_capable()
    dev = device()
    @memoize key=pointer(dev)::id{MTLDevice} begin
        metal_support() >= v"4" && MTL.supports_family(dev, MTL.MTLGPUFamilyMetal4)
    end::Bool
end

# The Apple GPU family of the device (7 for the M1, 8 for the M2, ...), or 0 if it reports
# none, for `gemm_tensor_tiles`.
@inline function gemm_tensor_family()
    dev = device()
    @memoize key=pointer(dev)::id{MTLDevice} begin
        something(MTL.highest_apple_family(dev), 0)
    end::Int
end

# The size class of the device's GPU, for `gemm_tensor_tiles`: the letter that ends the name
# of its architecture, `g` for the base chips (`applegpu_g13g` for the M1, `g14g` for the M2,
# `g18g` for the M6) and others for larger ones (`g15s` for the M3 Pro, `g14s` for the M2
# Max), or `?` for a name that isn't of that form. Apple doesn't document the letters; MLX
# selects its GEMM tiles by the same one.
@inline function gemm_tensor_tier()
    dev = device()
    @memoize key=pointer(dev)::id{MTLDevice} begin
        gpu_tier(String(dev.architecture.name))
    end::Char
end

function gpu_tier(arch::AbstractString)
    m = match(r"\Aapplegpu_g\d+([a-z])\z", arch)
    return m === nothing ? '?' : only(m[1])
end

# The number of GPU cores, for `gemm_tensor_splits`; the M1's 8 if the system doesn't say.
gemm_tensor_cores() = (n = num_gpu_cores(); n > 0 ? n : 8)

# simdgroups per threadgroup
const GEMM_TENSOR_WM = 2
const GEMM_TENSOR_WN = 2

# The size of the tile of `C` that one simdgroup computes, with 2×2 simdgroups per
# threadgroup. matmul2d requires tiles that are multiples of 8, at least one of them a
# multiple of 16. `family` is the Apple GPU family (see `gemm_tensor_family`), `tier` its
# size class (see `gemm_tensor_tier`), `narrow` says that both inputs take at most 2 bytes
# per element (only `Float16` was measured), `transA` that `A` is read transposed, as
# `(K, M)`, and `relaxed` that the operands are `Float32` ones that matmul2d may round (see
# `gemm_tensor!`). `K` is the length of the contraction, which one rule depends on; 0 selects
# as for a short one.
#
# No single tile is good everywhere: the best one depends on the GPU generation and size, on
# the shape of `C`, and for some shapes on the element type and on whether `A` is stored
# transposed. The rules below come from timing the 14 tiles with sides of 8, 16, 32 and 64
# that matmul2d accepts, other than 64×64 (the slowest in an earlier sweep), on an M1
# (Apple7), M2 (Apple8), M3 Pro (Apple9) and M6 (Apple11), all on macOS 27.2: about 100
# shapes per device and element type (`Float32` and `Float16`), covering squares from 256 to
# 4096, rectangles, products with 1 to 256 rows or columns, sizes that are not powers of
# two, and transposed operands, each over several fresh allocations (the median of the
# samples per tile). Each rule's tile has about the lowest geometric-mean slowdown, relative
# to each shape's fastest tile, over the shapes that the rule covers; close calls went to
# the tile with the smaller worst case, or the smaller loss against the previous selection.
# On average the result is within 3-12% of the fastest tile per device, also for a second
# set of shapes, measured on the same devices, that weren't used to choose the rules.
# Products with few rows or columns are the least predictable: their fastest tile changes
# erratically with the exact sizes, so some of them still run up to 2× slower than with
# their own best tile. The rules are checked in order, so e.g. a `C` with few rows and up to
# 16 columns counts as one with few columns.
#
# On the M3 and M6, and on families that weren't measured:
# - `C` with up to 16 columns, like a matrix-vector product, gets tall 64×16 tiles.
# - `C` with up to 32 rows gets 16×8 tiles, so that the threadgroup doesn't extend far past it.
# - `C` with few rows (up to 256, and at least 4× as many columns) gets 32×16 tiles, and `C`
#   with few columns (likewise) 16×64 ones.
# - Other products of up to 1024² elements get 32×16 tiles, which make more threadgroups.
# - Larger ones use the 32×32 that Apple's guide recommends.
# The M6 multiplies 2-byte inputs much faster than the M3, and larger tiles keep up with it:
# 64×32 for large products (1.4-1.5× faster at 3000² and 4096²) and for few columns, 64×16
# for few rows. Families other than the M3's (Apple9) are assumed to be like the M6. On the
# M3, 2-byte inputs with few columns want 16×16.
#
# From the tuning suites of an M5 (Apple10) and an M6 on macOS 27 (`Float16`, 95 shapes
# each; geometric means off each shape's fastest tile, M5 and M6): with 2-byte inputs they
# want wider tiles for more shapes.
# - 64×32 for `C` with 2 to 16 columns (0.0% and 1.7%, 5.3% and 8.4% with 64×16). A single
#   column wasn't timed with it and keeps 64×16.
# - 32×64 for `C` with few rows on the M5 only: 3.7% on both a 10-core and an 8-core one,
#   where 64×32 is 5.5% and 8.9%, and 64×16 32.5% and 36.5%. The M6 keeps 64×16 (6.9%, 9.4%
#   with 64×32), measured on one device.
# - 64×32 for other products of up to 1024² elements once the contraction is at least 4096:
#   over the 15 and 21 such products that were timed with several tiles, it is 1.3-3.1×
#   faster than 32×16 on the M5 and up to 5.8× on the M6 (`Float16` 700×900×16384: 8.2 ms
#   and 1.4 ms), where the four products of under 512² elements, which it splits into 3-5
#   slices, run within 8% of what they did. With shorter contractions 64×32 loses (1.3-1.7×
#   for 256³ and 384³); none between 1024 and 4096 were timed.
# `C` with up to 32 rows keeps 16×8. 16×64 is faster for it on those two devices (4.1% and
# 1.8%, where 16×8 is 10.3% and 4.3%), but not on an M5 with 8 GPU cores: 18.4%, hardly
# better than the 21.0% of 16×8, with 8×4096×4096 taking 0.85 ms in place of 0.42 ms.
#
# The M1 and M2 differ in more ways. With up to 16 rows they want 8×16 tiles, 32×16 with up
# to 32, and 32×32 with few rows. On the M1, 4-byte inputs with few rows want 16×64 once `C`
# has over 512² elements, which is 12.7% off the fastest tile over 13 such shapes where
# 32×32 for all of them is 27.5%. Up to 512² elements 16×64 is 1.2-1.5× slower there
# (64×4096×4096, and 128×512 with contractions of 2048 and 8192; none between 512² and
# 480000 elements were timed). The M2 is fastest with 32×32. When `A` is stored transposed,
# products with few columns
# are fastest with tiles of 8 or 16 rows; otherwise 2-byte inputs with few columns want
# 32×32. Small products want 16×32 on the M1. Large `Float32` products want tiles of 2048
# elements, 32×64 on the M1 and 64×32 on the M2 once `M` exceeds 2048: with 32×32, a 4096²
# product runs 2.3× (M1) and 2.8× (M2) slower, and on the M2 its time varies between 82 and
# 177 ms over fresh allocations. Some sizes between 2048 and 6000 that aren't powers of two
# run 10-18% faster with 32×32 on the M2, a smaller loss than the one 64×32 avoids. Large
# 2-byte products keep 32×32.
#
# Those M1 and M2 rules don't suit the larger chips of those generations (Pro, Max and Ultra,
# with up to 8× as many GPU cores). Measured the same way on an M2 Max (`applegpu_g14s`, 30
# cores), they are 1.1-1.2× slower than the fastest tile on average, and up to 2.5× for
# products with few columns. The larger chips keep the earlier selection, which was tuned on
# that M2 Max and is within 5-10% of the fastest tile there: tiles of 16, which make more
# threadgroups, the rows growing to 32 from 512² elements and the columns from 2048², and 8
# columns for products of up to 8. `C` with up to 8 rows gets 8×16 tiles, which are 1.3-1.6×
# faster than 16×16 for it.
#
# With `relaxed`, the M5 and later GPUs (Apple10+) multiply `Float32` operands with the matrix
# instruction they use for 2-byte ones, and want 64×32 tiles for all products other than those
# with few rows or up to 16 columns or 32 rows, which keep their tiles. On the M6, the 32×32
# tiles that are best at full precision run 2× slower relaxed than without (55 vs 28 ms at
# 4096³), and 64×32 ones 1.5× faster (18 ms). Over 36 shapes, timed with 5-8 tiles each, the
# selection is within 7% of the fastest tile on average and 1.3× at worst, except for one
# product with few rows (1.9×), and on average 1.7× faster than at full precision (up to
# 2.6×, never slower). 64×16 tiles are up to 1.3× faster for some products between 1536² and
# 2560² elements, but 1.7× slower at 3000². Products with few rows are as erratic as at full
# precision and keep its 32×16. Earlier families ignore `relaxed_precision`, so their tiles
# don't depend on it.
function gemm_tensor_tiles(M::Integer, N::Integer; family::Integer, tier::Char,
                           narrow::Bool = false, transA::Bool = false, relaxed::Bool = false,
                           K::Integer = 0)
    few_rows = M <= 256 && N >= 4M
    few_cols = N <= 256 && M >= 4N
    if (family == 7 || family == 8) && tier ∉ ('p', 'g')
        M <= 8 && return (8, 16)
        tm = M * N >= 512 * 512 && M >= 64 ? 32 : 16
        tn = M * N >= 2048 * 2048 && N >= 64 ? 32 : N <= 8 ? 8 : 16
        return (tm, tn)
    elseif family == 7 || family == 8
        N <= 16 && return transA ? (8, 32) : (64, 16)
        M <= 16 && return (8, 16)
        M <= 32 && return (32, 16)
        few_rows && return family == 7 && !narrow && M * N > 512 * 512 ? (16, 64) : (32, 32)
        few_cols && return transA ? (16, 32) : narrow ? (32, 32) : (16, 64)
        M * N <= 1024 * 1024 && return family == 7 ? (16, 32) : (32, 16)
        narrow && return (32, 32)
        family == 7 && return (32, 64)
        return M > 2048 ? (64, 32) : (32, 32)
    else
        fast = narrow && family != 9
        N <= 16 && return fast && N > 1 ? (64, 32) : (64, 16)
        M <= 32 && return (16, 8)
        few_rows && return !fast ? (32, 16) : family == 10 ? (32, 64) : (64, 16)
        relaxed && family >= 10 && return (64, 32)
        few_cols && return fast ? (64, 32) : narrow ? (16, 16) : (16, 64)
        M * N <= 1024 * 1024 && return fast && K >= 4096 ? (64, 32) : (32, 16)
        return fast ? (64, 32) : (32, 32)
    end
end

# A matrix with contiguous, non-overlapping columns in increasing order, as an array starting
# at its first element and its column stride, so a tensor can be laid over it in place.
# `nothing` for other layouts, and for spans that tensor indices (`Int32`) can't address.
tensor_layout(X::MtlMatrix) = (X, size(X, 1))
function tensor_layout(X::MtlMatrixRangeView{T}) where {T}
    stride(X, 1) == 1 || return nothing
    ld = size(X, 2) == 1 ? size(X, 1) : stride(X, 2)
    ld >= size(X, 1) || return nothing
    len = (size(X, 2) - 1) * ld + size(X, 1)
    len <= typemax(Int32) || return nothing
    return (GPUArrays.derive(T, parent(X), (len,), Base.first_index(X) - 1), ld)
end

# Fill `D` with `op(X)`, gathered through `opelem` so transposes and Symmetric/Hermitian
# wrappers are applied.
function gemm_tensor_pack_kernel!(D, X, ::Val{TX}) where {TX}
    i, j = Tuple(thread_position_in_grid())
    if i <= size(D, 1) && j <= size(D, 2)
        @inbounds D[i, j] = opelem(X, Val(TX), i, j)
    end
    return
end

function gemm_tensor_pack(X, tX::Char, dims::Dims{2})
    D = MtlMatrix{eltype(X)}(undef, dims)
    @metal threads = (16, 16) groups = cld.(dims, 16) gemm_tensor_pack_kernel!(D, X, Val(tX))
    return D
end

# An operand as the kernel reads it: the array, its column stride, and whether it is stored
# transposed. Operands that can't be read in place are packed into a dense copy of op(X).
function tensor_operand(X::MtlMatrixOperand, tX::Char, dims::Dims{2})
    layout = tX in ('N', 'T', 'C') ? tensor_layout(X) : nothing
    if layout === nothing
        D = gemm_tensor_pack(X, tX, dims)
        return D, size(D, 1), false
    end
    return layout..., tX !== 'N'
end

# whether the scalar `x` converts to the integer `T` exactly, as `gemm_tensor!` converts it
function tensor_scalar(::Type{T}, x::Number) where {T <: Integer}
    try
        convert(T, x)
        return true
    catch err
        err isa InexactError || rethrow()
        return false
    end
end

# Whether `gemm_tensor!` can compute `C = α·op(A)·op(B) + β·C` for these operands: a Metal4
# device and an element type combination in `GEMM_TENSOR_ELTYPES`. Every supported eltype is
# real, so an adjoint is a transpose. Shapes, transposes, wrappers, views and α/β are all
# handled by `gemm_tensor!`, except for:
# - an integer C with α or β that its eltype can't represent (e.g. fractional ones). The
#   generic kernel scales before converting to C's eltype, so `0.5·6` gives 3, and a result
#   that isn't an integer throws, as on the CPU;
# - matrices that tensor indices (`Int32`) can't address.
@inline function supports_tensor_matmul(C, A, B, cA::Char, cB::Char,
                                        alpha::Number, beta::Number)
    tensor_matmul_capable() || return false
    gemm_tensor_eltype(eltype(A), eltype(B), eltype(C)) || return false
    eltype(C) <: Integer && !(tensor_scalar(eltype(C), alpha) && tensor_scalar(eltype(C), beta)) &&
        return false
    K = contraction_length(cA, A)
    return all(<=(typemax(Int32)), (length(C), size(C, 1) * K, K * size(C, 2)))
end

"""
    Metal.gemm_tensor!(C, A, B, α=true, β=false, cA='N', cB='N'; tile_m=0, tile_n=0,
                       splits=0, relaxed=false)

Compute `C = α·op(A)·op(B) + β·C` via `tensor_ops::matmul2d`, one simdgroup per
`tile_m × tile_n` tile of `C` (Metal 4 only). The operands must be nonempty and conform;
callers must check [`Metal.supports_tensor_matmul`](@ref) first. Matrices, and views with contiguous columns in
increasing order, are read in place, also when transposed; other operands are packed into
dense copies first. `α` and `β` are applied by the kernel that computes the product, unless
`C` can't be written in place or the contraction is split: a long contraction of a product
with few tiles is split into slices (see `gemm_tensor_splits`). The product, or the partial
products of the slices, then go to a workspace that a second kernel adds up, scales and
combines with `C`.
`tile_*=0` selects the tiles by the rule in `gemm_tensor_tiles`; pass explicit ones to tune. Tiles
must be multiples of 8, and at least one of them a multiple of 16. `splits=0` likewise selects
the number of slices by the rule in `gemm_tensor_splits`; an explicit one is only limited by
the length of the contraction, not by the size of the workspace. `relaxed=true` lets
matmul2d reduce the precision of `Float32` operands, see [`Metal.matmul_precision`](@ref).
"""
function gemm_tensor!(C::MtlMatrixOperand, A::MtlMatrixOperand, B::MtlMatrixOperand,
                      alpha::Number = true, beta::Number = false,
                      cA::Char = 'N', cB::Char = 'N';
                      tile_m::Integer = 0, tile_n::Integer = 0, splits::Integer = 0,
                      relaxed::Bool = false)
    M, N = size(C)
    K = contraction_length(cA, A)
    splits >= 0 || throw(ArgumentError("the number of slices can't be negative; got $splits"))
    tile_m >= 0 && tile_n >= 0 && tile_m % 8 == 0 && tile_n % 8 == 0 &&
        (tile_m == 0 || tile_n == 0 || tile_m % 16 == 0 || tile_n % 16 == 0) ||
        throw(ArgumentError("matmul2d tiles must be multiples of 8, one of them of 16; got $tile_m×$tile_n"))

    Ad, lda, trA = tensor_operand(A, cA, (M, K))
    Bd, ldb, trB = tensor_operand(B, cB, (K, N))

    # Only `Float32` operands are affected by the descriptor's `relaxed_precision`: on Apple10
    # and later GPUs (M5+), matmul2d then multiplies them with the matrix instruction that
    # 2-byte operands always use, which rounds them to about TF32 precision first. Earlier
    # GPUs ignore it. Other operand types aren't relaxed, which keeps their kernels shared.
    relaxed &= eltype(A) === eltype(B) === Float32
    plan = gemm_tensor_plan(M, N, K; family = gemm_tensor_family(), tier = gemm_tensor_tier(),
                            cores = gemm_tensor_cores(),
                            narrow = max(sizeof(eltype(A)), sizeof(eltype(B))) <= 2, trA,
                            relaxed, tile_m, tile_n, splits)

    # What the kernel does with the product, see `gemm_tensor_tile!`. matmul2d can't scale,
    # but it does all there is to do for α = 1 with β = 0 or 1; otherwise α and β are applied
    # in the thread-local memory of a cooperative tensor. A C that can't be laid out as a
    # tensor, and a split contraction, get the product in a workspace instead, with the
    # partial products of the slices next to each other, which `gemm_tensor_reduce_kernel!`
    # adds up, scales and combines with C.
    #
    # Scaling is done in `Tt`, `Float32` for a float destination, and converted on the store
    # into C, like the simd kernel does. α, β and the unscaled product can be out of range for
    # `Float16` while the result is not, and a narrow C is rounded once, after the slices have
    # been added up. Converting the scalars on the host also keeps `Float64` values and
    # `Bool * BFloat16` out of the kernels, which can't compile them. `matmul2d` produces
    # `Float32` for every input combination that has a float output, and `Int32` for the
    # others, so the product has the type `Tt` too.
    Tt = eltype(C) <: Integer ? eltype(C) : Float32
    α = convert(Tt, alpha)
    β = convert(Tt, beta)
    layout = plan.slices == 1 ? tensor_layout(C) : nothing
    if layout === nothing
        dest, ldc = MtlMatrix{Tt}(undef, M, N * plan.slices), M
        mode = :overwrite
    else
        dest, ldc = layout
        mode = if isone(α) && (iszero(β) || isone(β))
            iszero(β) ? :overwrite : :accumulate
        else
            iszero(β) ? :scale : :scale_add
        end
    end

    tile_m, tile_n = plan.tile
    nthreads = GEMM_TENSOR_WM * GEMM_TENSOR_WN * 32
    @metal threads = nthreads groups = (plan.groups..., plan.slices) gemm_tensor_kernel!(
        dest, Ad, Bd, α, β, Int32(M), Int32(N), Int32(K), Int32(plan.ks), Int32(ldc),
        Int32(lda), Int32(ldb), Val(Int32(tile_m)), Val(Int32(tile_n)), Val(mode), Val(trA),
        Val(trB), Val(relaxed))

    if layout === nothing
        @metal threads = 256 groups = cld(M * N, 256) gemm_tensor_reduce_kernel!(
            C, dest, α, β, Int32(plan.slices), Val(!iszero(β)))
        # (the buffer is only released once the kernels that use it are done, see `free`)
        unsafe_free!(dest)
    end
    return C
end

## split-K

# However long the contraction, the tile decomposition gives a product with a small `C` few
# threadgroups: 64×64×65536 makes two, which leave most of the GPU idle. Splitting the
# contraction into slices makes more of them. The threadgroups of each slice write its partial
# product to an M×N matrix of its own in a workspace, and a second kernel adds them up.

# the contraction is split into slices of a multiple of this
const GEMM_TENSOR_SPLIT_K = 32

# The number of slices to split a contraction of length `K` into, for a product whose tile
# decomposition gives `groups` threadgroups, on a GPU of Apple family `family` with `cores`
# cores; 1 to not split it. `narrow` says that both inputs take at most 2 bytes per element.
#
# A product is split into as many slices as keep the threadgroups of all of them within five
# per GPU core, with slices of at least 512 (but the last, which takes what remains), at most
# 32 slices, and a workspace (4 bytes per element of each partial product) of at most 32 MiB.
# More threadgroups don't make up for the overhead of the workspace and of the second kernel:
# on the M1 (8 cores), 256×256×4096 has 32 threadgroups and runs 8-17% slower in 2 or 4
# slices, while the M3 Pro (14 cores) runs 256×256×16384 (32 threadgroups) 1.1-1.2× faster
# in 2. Some products are slower in a few slices than in one, but faster in many: on the
# M3 Pro, 333×222×15000 (42 threadgroups) takes 0.81 ms, 1.16-1.25 ms in 2-4 slices, and
# 0.75 ms in 8.
#
# A contraction of at least 8192 is split further, even when the product has enough
# threadgroups: into slices of about 2048 for products with a 4-byte input, and of about 4096
# for 2-byte ones on the M1 and M2 generations (or longer ones, to stay within 32 slices and
# the workspace's bound). All of the M1, M2, M2 Max, M3 Pro, M5 and M6 multiply such
# contractions more slowly per element than shorter ones: e.g. `Float32` 512×512×16384 runs
# in 6.1 ms instead of 8.2 on the M1, 3.5 instead of 7.3 on the M2, 2.3 instead of 3.7 on the
# M3 Pro, and 2.0 instead of 5.1 on the M6. That holds whatever the size of the product: on
# the M2, `Float32` 2048×1024×8192 takes 51 ms unsplit and 20 ms in 4 slices, and `Float16`
# 400×120×32768 3.2 ms and 1.6 ms in 8; on the M6, `Float32` 300×300×32768 6.0 ms and 2.5 ms
# in 16. Over 82 products with contractions of 2048 to 50000 per device and type, each timed
# with up to 11 numbers of slices, this selection is on average 6-12% slower than the fastest
# of them for `Float32` on an M1, M2, M2 Max, M5 and M6 (11-24% when only products of 512²
# to 1024² elements were split like this), and 7-8% for `Float16` on the first three
# (13-18% when split for their threadgroups only). The M1 is the exception for `Float32`:
# outside of products of 512² to 1024² elements, 9 of the products are over 10% slower
# split like this and 7 over 10% faster (250×250×32768 takes 7.4 ms unsplit and 9.9 ms in 16
# slices), so its generation only splits that band for the length of the contraction. It
# would rather have slices of about 1024, which the M2 Max loses with. Some products lose
# elsewhere too: on the M6, `Float32` 512×128×32768 takes 1.1 ms in 3 slices and 2.1 ms in
# 16, and on the M2 `Float16` 2048×2048×16384 takes 64 ms unsplit and 99 ms in 2.
# Contractions below 8192 don't gain on average (2048×1024×4096 loses). Neither do 2-byte
# products on the M5 and M6, and relaxed `Float32` ones there, which matmul2d multiplies like
# 2-byte ones: on the M6, 512×512×16384 takes 1.1 ms unsplit and 1.3 in slices of 2048, and
# 1024×1024×8192 2.2 and 2.6 ms. Other families weren't measured with 2-byte inputs and
# don't split them for the length of the contraction either.
#
# A larger workspace gains little: with a bound of 128 MiB, the M2 and M5 are 1-2 points
# closer to the fastest number of slices for `Float32`, and the M1 and M2 Max half a point
# further from it.
function gemm_tensor_splits(M::Integer, N::Integer, K::Integer, groups::Integer;
                            cores::Integer, family::Integer, narrow::Bool = false)
    maxsplits = min(32, (32 << 20) ÷ (4 * M * N), K ÷ 512)
    splits = clamp((5 * cores) ÷ groups, 1, max(maxsplits, 1))
    # the length of the slices of a long contraction, 0 to not split it for its length
    slice = !narrow ? 2048 : family == 7 || family == 8 ? 4096 : 0
    family == 7 && !narrow && !(512 * 512 <= M * N <= 1024 * 1024) && (slice = 0)
    if slice != 0 && K >= 8192
        splits = max(splits, min(K ÷ slice, maxsplits))
    end
    return splits
end

# How `gemm_tensor!` launches an M×N×K product: the tile of `C` that a simdgroup computes, the
# threadgroups along M and N, and the slices the contraction is split into, of length `ks`. The
# last slice takes what remains, so there can be fewer of them than `gemm_tensor_splits` asks
# for. `trA` says that A is read transposed, as `gemm_tensor!` prepared it, and `relaxed` that
# the operands are `Float32` ones that matmul2d may round; a `tile_m` or `tile_n` of 0 is
# selected by `gemm_tensor_tiles`, for the GPU's `family` and `tier`, and `splits` of 0 by
# `gemm_tensor_splits`.
function gemm_tensor_plan(M::Integer, N::Integer, K::Integer; family::Integer,
                          tier::Char, cores::Integer, narrow::Bool, trA::Bool, relaxed::Bool = false,
                          tile_m::Integer = 0, tile_n::Integer = 0, splits::Integer = 0)
    if tile_m == 0 || tile_n == 0
        auto_m, auto_n = gemm_tensor_tiles(M, N; family, tier, transA = trA, narrow, relaxed, K)
        # next to an explicit tile of 8, the selected one needs to be a multiple of 16, and
        # next to one of 64 it stays at 32, as 64×64 is always slower
        pick(given, auto) = given % 16 != 0 && auto % 16 != 0 ? 16 :
                            given == 64 && auto == 64 ? 32 : auto
        if tile_m != 0
            tile_n = pick(tile_m, auto_n)
        elseif tile_n != 0
            tile_m = pick(tile_n, auto_m)
        else
            tile_m, tile_n = auto_m, auto_n
        end
    end
    groups = (cld(M, tile_m * GEMM_TENSOR_WM), cld(N, tile_n * GEMM_TENSOR_WN))
    # (relaxed `Float32` operands are multiplied like 2-byte ones, see `gemm_tensor_splits`)
    if splits == 0
        splits = gemm_tensor_splits(M, N, K, prod(groups); cores, family,
                                    narrow = narrow || relaxed && family >= 10)
    end
    ks = splits == 1 ? K : cld(cld(K, splits), GEMM_TENSOR_SPLIT_K) * GEMM_TENSOR_SPLIT_K
    return (; tile = (tile_m, tile_n), groups, ks, slices = cld(K, ks))
end

# Adds up the `S` partial products in `W` in the order of the slices, so the result doesn't
# depend on the order in which they were computed, and scales the sum and adds `β·C` before
# converting the result to C's element type once. With `β = 0`, C is not read, so whatever
# it holds (e.g. NaN) doesn't reach the result. C is indexed as a matrix, so with `S = 1` this
# is also how the product reaches a C that can't be laid out as a tensor.
function gemm_tensor_reduce_kernel!(C, W, alpha::P, beta::P, S::Int32,
                                    ::Val{BETA}) where {P, BETA}
    M = unsafe_trunc(Int32, size(C, 1))
    MN = M * unsafe_trunc(Int32, size(C, 2))
    idx = unsafe_trunc(Int32, thread_position_in_grid().x) - Int32(1)
    idx < MN || return
    acc = @inbounds W[idx + Int32(1)]
    z = Int32(1)
    while z < S
        acc += @inbounds W[z * MN + idx + Int32(1)]
        z += Int32(1)
    end
    j = div(idx, M)
    i = idx - j * M
    acc *= alpha
    BETA && (acc += beta * convert(P, @inbounds C[i + Int32(1), j + Int32(1)]))
    @inbounds C[i + Int32(1), j + Int32(1)] = acc
    return
end

## matrix-vector kernels

# `y = α·op(A)·x + β·y` streams A from memory once and does two flops per element, so it is
# bound by memory bandwidth, and the GEMM kernels (built for reuse of tiles) leave most of it
# on the table. These kernels read A in place, in the order it is stored, and accumulate in
# `Float32`. A is a column-major matrix with column stride `ld`; x and y are vectors with
# element strides `incx` and `incy`. All indices are 0-based and fit `Int32`.

# A[i, k] for the `R` rows i0+1:i0+R of column k, at `base = i0 + k·ld`
@inline gemv_rows(A, base, ::Val{R}) where {R} =
    ntuple(j -> Float32(@inbounds A[base + j]), Val(R))
@inline gemv_axpy(acc, a, xk, ::Val{R}) where {R} =
    ntuple(j -> muladd(a[j], xk, acc[j]), Val(R))
@inline gemv_axpy(acc, as, xs, ::Val{R}, ::Val{0}) where {R} = acc
@inline gemv_axpy(acc, as, xs, ::Val{R}, ::Val{U}) where {R, U} =
    gemv_axpy(gemv_axpy(acc, as[U], xs[U], Val(R)), as, xs, Val(R), Val(U - 1))

# U steps of the K loop at once, so that all of their loads are in flight together
@inline function gemv_n_steps(acc, A, x, r0, k, ld, incx, ::Val{KT}, ::Val{R}, ::Val{U}) where {KT, R, U}
    xs = ntuple(u -> Float32(@inbounds x[(k + Int32((u - 1) * KT)) * incx + Int32(1)]), Val(U))
    as = ntuple(u -> gemv_rows(A, r0 + (k + Int32((u - 1) * KT)) * ld, Val(R)), Val(U))
    return gemv_axpy(acc, as, xs, Val(R), Val(U))
end

@inline function gemv_store!(y, i, incy, v, alpha, beta, ::Val{BETA}) where {BETA}
    yi = i * incy + Int32(1)
    # β = 0 doesn't read y, so that NaNs in it don't propagate
    @inbounds y[yi] = BETA ? alpha * v + beta * Float32(y[yi]) : alpha * v
    return
end

# `y = α·A·x + β·y`, where y[i] = Σ_k A[i, k]·x[k] runs down the columns of A. Every thread
# accumulates `R` consecutive rows, so a simdgroup reads a contiguous stretch of 32·R
# elements of a column at a time. The `KT` simdgroups of a threadgroup share its 32·R rows,
# each taking every KT-th column, and add their partial sums in threadgroup memory. A thread
# with fewer than R rows left before M accumulates the last R rows of A instead, overlapping
# its neighbour, and stores only its own: masking its loads would keep it out of the unrolled
# loop and make it the last to finish. That takes `R <= M`.
function gemv_n_kernel!(y, A, x, alpha::Float32, beta::Float32, M::Int32, K::Int32,
                        ld::Int32, incx::Int32, incy::Int32,
                        ::Val{R}, ::Val{KT}, ::Val{U}, ::Val{BETA}) where {R, KT, U, BETA}
    lane = Int32(thread_index_in_simdgroup()) - Int32(1)
    sg = Int32(simdgroup_index_in_threadgroup()) - Int32(1)
    tg0 = (Int32(threadgroup_position_in_grid().x) - Int32(1)) * Int32(32 * R)
    own0 = tg0 + lane * Int32(R)        # the first of this thread's rows
    r0 = min(own0, M - Int32(R))        # the first row it accumulates

    acc = ntuple(_ -> 0.0f0, Val(R))
    k = sg
    if own0 < M
        while k + Int32((U - 1) * KT) < K
            acc = gemv_n_steps(acc, A, x, r0, k, ld, incx, Val(KT), Val(R), Val(U))
            k += Int32(U * KT)
        end
        while k < K
            xk = Float32(@inbounds x[k * incx + Int32(1)])
            acc = gemv_axpy(acc, gemv_rows(A, r0 + k * ld, Val(R)), xk, Val(R))
            k += Int32(KT)
        end
    end

    # rows r0:r0+R-1 end before M, and the thread's own are those from own0 on
    if KT == 1
        for j in 1:R
            i = r0 + Int32(j - 1)
            i >= own0 && gemv_store!(y, i, incy, acc[j], alpha, beta, Val(BETA))
        end
    else
        partial = MtlThreadGroupArray(Float32, (32 * R, KT))
        for j in 1:R
            i = r0 + Int32(j - 1)
            if i >= own0
                @inbounds partial[i - tg0 + Int32(1), sg + Int32(1)] = acc[j]
            end
        end
        threadgroup_barrier(MemoryFlagThreadGroup)
        t = sg * Int32(32) + lane
        while t < Int32(32 * R)
            i = tg0 + t
            if i < M        # the rows past M have no partial sums
                v = 0.0f0
                for q in 1:KT
                    v += @inbounds partial[t + Int32(1), q]
                end
                gemv_store!(y, i, incy, v, alpha, beta, Val(BETA))
            end
            t += Int32(32 * KT)
        end
    end
    return
end

# x[k:k+V-1], and the same elements of column `cb` of A (at `cb = j·ld`)
@inline gemv_t_x(x, k, incx, ::Val{V}) where {V} =
    ntuple(v -> Float32(@inbounds x[(k + Int32(v - 1)) * incx + Int32(1)]), Val(V))
@inline gemv_t_a(A, cb, k, ::Val{V}) where {V} =
    ntuple(v -> Float32(@inbounds A[cb + k + Int32(v)]), Val(V))
# the same for the elements before K, zero after
@inline gemv_t_x(x, k, K, incx, ::Val{V}) where {V} =
    ntuple(v -> k + Int32(v - 1) < K ? Float32(@inbounds x[(k + Int32(v - 1)) * incx + Int32(1)]) : 0.0f0, Val(V))
@inline gemv_t_a(A, cb, k, K, ::Val{V}) where {V} =
    ntuple(v -> k + Int32(v - 1) < K ? Float32(@inbounds A[cb + k + Int32(v)]) : 0.0f0, Val(V))
@inline gemv_dot(acc, a, xs, ::Val{0}) = acc
@inline gemv_dot(acc, a, xs, ::Val{V}) where {V} =
    gemv_dot(muladd(a[V], xs[V], acc), a, xs, Val(V - 1))
@inline function gemv_t_step(acc, A, x, cbs, k, incx, ::Val{C}, ::Val{V}) where {C, V}
    xs = gemv_t_x(x, k, incx, Val(V))
    as = ntuple(c -> gemv_t_a(A, cbs[c], k, Val(V)), Val(C))
    return ntuple(c -> gemv_dot(acc[c], as[c], xs, Val(V)), Val(C))
end
@inline function gemv_t_step(acc, A, x, cbs, k, K, incx, ::Val{C}, ::Val{V}) where {C, V}
    xs = gemv_t_x(x, k, K, incx, Val(V))
    as = ntuple(c -> gemv_t_a(A, cbs[c], k, K, Val(V)), Val(C))
    return ntuple(c -> gemv_dot(acc[c], as[c], xs, Val(V)), Val(C))
end

# The sum of a value over each run of `L` consecutive lanes of a simdgroup (a power of two),
# in every lane of the run.
@inline simd_sum(v::Float32, ::Val{1}) = v
@inline simd_sum(v::Float32, ::Val{L}) where {L} =
    simd_sum(v + simd_shuffle_xor(v, UInt8(L ÷ 2)), Val(L ÷ 2))
@inline simd_sum(acc::NTuple{C, Float32}, runs::Val) where {C} =
    ntuple(c -> simd_sum(acc[c], runs), Val(C))

# `y = α·transpose(A)·x + β·y` for A stored as K×M, where y[j] is the dot product of column j
# of A with x. A thread accumulates `C` outputs, from `V` consecutive elements of x and of
# their columns at a time. The 32 lanes of a simdgroup are `LC` runs of 32÷LC lanes: the
# lanes of a run split K between them, so that they read a contiguous stretch of each of
# their `C` columns at a time, and add up their sums with simdgroup shuffles; the runs lie
# side by side across the outputs, so a simdgroup computes LC·C of them. With `LC = 1` all
# lanes split K, which suits a long x. With a short one most of them would have no elements,
# and more runs give them outputs instead. A threadgroup is a WC×WK grid of simdgroups: WC
# of them for different columns, and WK splitting K between them, whose partial sums are
# added in threadgroup memory.
function gemv_t_kernel!(y, A, x, alpha::Float32, beta::Float32, M::Int32, K::Int32,
                        ld::Int32, incx::Int32, incy::Int32,
                        ::Val{C}, ::Val{V}, ::Val{WC}, ::Val{WK}, ::Val{LC},
                        ::Val{BETA}) where {C, V, WC, WK, LC, BETA}
    LK = 32 ÷ LC        # the lanes of a run
    lane = Int32(thread_index_in_simdgroup()) - Int32(1)
    sg = Int32(simdgroup_index_in_threadgroup()) - Int32(1)
    wc = sg % Int32(WC); wk = sg ÷ Int32(WC)
    lc = lane ÷ Int32(LK); lk = lane % Int32(LK)
    tg0 = (Int32(threadgroup_position_in_grid().x) - Int32(1)) * Int32(WC * LC * C)
    j0 = tg0 + (wc * Int32(LC) + lc) * Int32(C)

    # past the last column, read the last one again rather than branch around the loads
    cbs = ntuple(c -> min(j0 + Int32(c - 1), M - Int32(1)) * ld, Val(C))
    acc = ntuple(_ -> 0.0f0, Val(C))
    k = (wk * Int32(LK) + lk) * Int32(V)
    while k + Int32(V) <= K
        acc = gemv_t_step(acc, A, x, cbs, k, incx, Val(C), Val(V))
        k += Int32(LK * V * WK)
    end
    if k < K
        acc = gemv_t_step(acc, A, x, cbs, k, K, incx, Val(C), Val(V))
    end
    acc = simd_sum(acc, Val(LK))

    if WK == 1
        # every lane of a run has its sums, and they share out the stores
        for c in 1:C
            j = j0 + Int32(c - 1)
            lk == Int32((c - 1) % LK) && j < M &&
                gemv_store!(y, j, incy, acc[c], alpha, beta, Val(BETA))
        end
    else
        partial = MtlThreadGroupArray(Float32, (WC * LC * C, WK))
        if lk == 0
            for c in 1:C
                @inbounds partial[(wc * Int32(LC) + lc) * Int32(C) + Int32(c), wk + Int32(1)] = acc[c]
            end
        end
        threadgroup_barrier(MemoryFlagThreadGroup)
        t = sg * Int32(32) + lane
        while t < Int32(WC * LC * C)
            v = 0.0f0
            for q in 1:WK
                v += @inbounds partial[t + Int32(1), q]
            end
            j = tg0 + t
            j < M && gemv_store!(y, j, incy, v, alpha, beta, Val(BETA))
            t += Int32(32 * WC * WK)
        end
    end
    return
end

# Launch parameters, measured on M1, M2 and M6 over M, K = 256…65536 with `Float32` and
# `Float16`: threads per threadgroup, threadgroups, and the kernel's parameters. Both kernels
# reach the memory bandwidth once enough loads are in flight. For A·x, that takes 8 rows per
# thread for tall matrices, and enough simdgroups splitting K for about 128 of them in all
# when there are few rows. The threadgroups stay at 512 threads or fewer, which all of these
# configurations support. The transposed kernel takes four columns per thread, and splits
# them over up to 16 simdgroups, as many as leave each simdgroup two steps of its loop.
#
# With all 32 lanes splitting an x of up to 64 elements, most lanes of the transposed kernel
# have no elements, and it launches 32 threads for every 4 outputs: for an x of 1, 4 and 16
# it was 3-16×, 2.6-9× and 1.3-5.5× slower than the fastest of the tensor kernel and MPSGraph
# on an M1, M2, M2 Max, M5 and M6. Such an x is split between only as many lanes as leave
# each two steps of its loop (one lane up to 15 elements, 8 at 64), and the others lie side
# by side across the outputs, as MLX's kernel has them for an x of up to 64. An x of fewer
# than 4 elements is read whole, without the masked last step. On an M2 Max, with 2^24
# elements of A, that takes an x of 1, 4 and 16 from 12.9, 2.3 and 0.55 ms to 0.33, 0.24 and
# 0.18 ms for `Float32`, and from 12.6, 2.4 and 0.59 ms to 0.26, 0.11 and 0.092 ms for
# `Float16`, 1.3-7× faster than the fastest of the tensor kernel and MPSGraph, and within
# 16% of the fastest layout but for a `Float16` x of 1 (0.17 ms with 8 columns per thread,
# which is slower for `Float32`). Lengths from 32, and other devices, weren't timed: the
# layout follows the rule for the simdgroups there.
function gemv_config(tA::Char, M::Integer, K::Integer)
    if tA === 'N'
        R = M >= 4096 ? 8 : M >= 1024 ? 4 : 1
        groups = cld(M, 32 * R)
        KT = 1
        while KT < min(16, 64 ÷ R) && groups * KT < 128
            KT *= 2
        end
        return 32 * KT, groups, (R, KT, 4)
    else
        C, WC = 4, 1
        V = clamp(K, 1, 4)
        LK = 32                                     # the lanes that split K
        if K <= 64
            LK = 1
            while 2 * LK * V * 2 <= K               # 2·LK lanes, 2 steps of V each
                LK *= 2
            end
        end
        LC = 32 ÷ LK
        WK = 1
        while WK < 16 && 2 * WK * 32 * V * 2 <= K   # 2·WK simdgroups, 2 steps of 32·V each
            WK *= 2
        end
        return 32 * WC * WK, cld(M, WC * LC * C), (C, V, WC, WK, LC)
    end
end

# A single output, `y[1] = α·Σ a[k]·x[k] + β·y[1]`, is the dot product of x with the row of A
# (for A·x, its elements a column stride apart) or with its column (transposed). The kernels
# above share out the outputs, so they give it a single threadgroup, and for A·x a single
# lane of each of its simdgroups: 16 threads read all of A. The reductions of GPU arrays
# share out the elements instead, so a long x goes to them: the sum of the products in
# `Float32`, into an array of one element that is then scaled and combined with y. On an M2
# Max, an x of 2^24 elements takes 0.40 ms for `Float32` and 0.21 ms for `Float16` like
# that, where the kernels above took 121 and 108 ms for A·x and 7.8 and 6.5 ms transposed
# (and the tensor kernel, in 512 slices, 1.4 and 1.3 ms). A kernel of our own for it, with
# MLX's blocks of 512 threads and 32 elements each and a second one to add up their sums,
# took as long (0.40 and 0.22 ms). `gemv_as_dot` is whether a product is run like this: one
# with a single output, and an x long enough to make up for the three kernels that take the
# place of one, which need about 0.03 ms for a short x there. A·x, which reads x with 16
# threads, takes longer than that from about 16384 elements (0.065 ms), and the transposed
# kernel, whose 512 threads all read it, from about 131072 (0.03-0.06 ms, and 0.05-0.075 ms
# at 262144).
gemv_as_dot(tA::Char, M::Integer, K::Integer) = M == 1 && K >= (tA === 'N' ? 16384 : 131072)
gemv_mul(a, x) = Float32(a) * Float32(x)
# the `n` elements of `v` that are `inc` apart, from its first (a contiguous view is an array,
# which the reductions read faster than a stepped one)
gemv_strided(v, inc, n) = inc == 1 ? view(v, 1:n) : view(v, range(1; step = inc, length = n))

# A vector along dimension `dim` of a matrix operand, as an array starting at its first element
# and its (positive) element stride, or `nothing`.
function gemv_vector(X::MtlMatrixOperand{T}, dim::Int) where {T}
    n = size(X, dim)
    s = n == 1 ? 1 : stride(X, dim)
    s > 0 || return nothing
    len = (n - 1) * s + 1
    len <= typemax(Int32) || return nothing
    X isa MtlMatrix && return (X, s)
    return (GPUArrays.derive(T, parent(X), (len,), Base.first_index(X) - 1), s)
end

# The operands of `C = α·op(A)·op(B) + β·C` as the matrix-vector kernels take them, with the
# kernel for `op` and its launch configuration, or `nothing` unless C and op(B) are single
# columns of the simd kernel's element types, A has contiguous columns, and op is a (conjugate)
# transpose of a real matrix or none.
function gemv_operands(C::MtlMatrixOperand, A::MtlMatrixOperand, B::MtlMatrixOperand,
                       tA::Char, tB::Char)
    size(C, 2) == 1 || return nothing
    gemm_simd_eltype(eltype(A), eltype(B), eltype(C)) || return nothing
    tA in ('N', 'T', 'C') && tB in ('N', 'T', 'C') || return nothing
    M = size(C, 1)
    K = length(B)
    # the kernels' `Int32` indices step past M and K by less than a threadgroup's worth
    max(M, K) <= typemax(Int32) ÷ 2 || return nothing
    threads, groups, params = gemv_config(tA, M, K)
    threads * groups <= typemax(UInt32) || return nothing
    Al = tensor_layout(A)
    xl = gemv_vector(B, tB === 'N' ? 1 : 2)
    yl = gemv_vector(C, 1)
    (Al === nothing || xl === nothing || yl === nothing) && return nothing
    length(first(Al)) <= typemax(Int32) || return nothing
    kernel = tA === 'N' ? gemv_n_kernel! : gemv_t_kernel!
    # (as a dot product, A is a vector: its row, a column stride apart, or its column)
    return (; M, K, A = Al[1], ld = Al[2], x = xl[1], incx = xl[2], y = yl[1], incy = yl[2],
            kernel, threads, groups, params,
            dot = gemv_as_dot(tA, M, K), inca = tA === 'N' ? Al[2] : 1)
end
supports_gemv(C, A, B, tA::Char, tB::Char) = gemv_operands(C, A, B, tA, tB) !== nothing

function gemv_native!(op, alpha, beta)
    α, β = Float32(alpha), Float32(beta)
    if op.dot
        # (`mapreducedim!` adds to what its destination holds)
        r = fill!(MtlVector{Float32}(undef, 1), 0.0f0)
        a = gemv_strided(op.A, op.inca, op.K)
        x = gemv_strided(op.x, op.incx, op.K)
        Base.mapreducedim!(identity, +, r, Broadcast.broadcasted(gemv_mul, a, x))
        # β = 0 doesn't read y, so that NaNs in it don't propagate
        if iszero(β)
            op.y .= α .* r
        else
            op.y .= α .* r .+ β .* op.y
        end
        # (the buffer is only released once the kernels that use it are done, see `free`)
        unsafe_free!(r)
        return
    end
    args = (op.y, op.A, op.x, α, β, Int32(op.M), Int32(op.K), Int32(op.ld), Int32(op.incx),
            Int32(op.incy), map(Val, op.params)..., Val(!iszero(β)))
    kernel = op.kernel
    @metal threads = op.threads groups = op.groups kernel(args...)
    return
end

## host entry points

# The simd kernel stages A/B as Float32 and contracts in Float32, so the only eltype-specific
# simdgroup ops are the load/store of `C`; `BFloat16` rides the same `bf16` simdgroup intrinsics
# (re-typed from i16 by GPUCompiler before Julia 1.13). See `device/intrinsics/simd.jl`.
@inline gemm_simd_eltype(::Type{<:Union{Float16, Float32, BFloat16}},
                          ::Type{<:Union{Float16, Float32, BFloat16}},
                          ::Type{<:Union{Float16, Float32, BFloat16}}) = true
@inline gemm_simd_eltype(::Type, ::Type, ::Type) = false

# Operand-support predicate for the simdgroup kernel, mirroring `supports_mps_matmul` /
# `supports_mpsgraph_matmul` / `supports_tensor_matmul`: it handles any transpose/α/β/shape/
# offset, so it only needs a float eltype.
@inline supports_simd_matmul(C, A, B, cA::Char, cB::Char, alpha::Number, beta::Number) =
    gemm_simd_eltype(eltype(A), eltype(B), eltype(C))

# tile configuration for the fast path. WM×WN simdgroups per threadgroup, each with
# a TM×TN grid of 8x8 accumulators (keep TM·TN ≤ 16 to avoid register spilling),
# contraction depth BK = 8·KB. BM×BN = (8·TM·WM)×(8·TN·WN) output per threadgroup.
# WM=WN=2 (128 threads, 4 simdgroups): matches MLX/m5-gemm; gives 4× more concurrent
# threadgroups per core vs WM=WN=4. TM=TN=4 gives 16 MACs per simdgroup per K-step
# (vs 4 for TM=TN=2), maximizing arithmetic intensity. KB=1: a deeper KB=2 tile halves the
# barrier count, but runs 3× slower on M1 and 20% slower on M3 Pro.
const GEMM_SIMD_WM = 2
const GEMM_SIMD_WN = 2
const GEMM_SIMD_TM = 4
const GEMM_SIMD_TN = 4
const GEMM_SIMD_KB = 1

# the unrolled tile staging (`load_tile`) gives every thread the same number of elements
let nthreads = GEMM_SIMD_WM * GEMM_SIMD_WN * 32, BK = 8 * GEMM_SIMD_KB
    @assert (8 * GEMM_SIMD_TM * GEMM_SIMD_WM * BK) % nthreads == 0
    @assert (8 * GEMM_SIMD_TN * GEMM_SIMD_WN * BK) % nthreads == 0
end

function gemm_simd!(C, A, B, alpha, beta, cA::Char, cB::Char)
    M = size(C, 1); N = size(C, 2)
    K = contraction_length(cA, A)
    WM = GEMM_SIMD_WM; WN = GEMM_SIMD_WN
    TM = GEMM_SIMD_TM; TN = GEMM_SIMD_TN; KB = GEMM_SIMD_KB
    BM = 8 * TM * WM; BN = 8 * TN * WN
    threads = WM * WN * 32
    groups = (cld(M, BM), cld(N, BN))
    # aligned tiles skip the bounds-checked edge path; α=1,β=0 skips the α/β arithmetic.
    # `simdgroup_store` addresses C by its leading dimension, so view destinations — like
    # `BFloat16` outputs (see `simd_direct_store`) — always take the edge path's f32
    # scratch, which accesses C elementwise.
    direct = C isa MtlMatrix && simd_direct_store(eltype(C))
    edge = !(M % BM == 0 && N % BN == 0) || !direct
    simple = isone(alpha) && iszero(beta)
    @metal threads=threads groups=groups gemm_simd_kernel!(
        C, A, B, Float32(alpha), Float32(beta), Int(M), Int(N), Int(K),
        Val(cA), Val(cB), Val(WM), Val(WN), Val(TM), Val(TN), Val(KB), Val(edge), Val(simple),
        Val(direct))
    return C
end

"""
    Metal.gemm!(C, tA, tB, A, B, α, β; kernel=:auto, relaxed=false)

Native GEMM computing `C = α·op_tA(A)·op_tB(B) + β·C` for `MtlMatrix` operands, or
range-based `view`s of them (including the destination).
`tA`/`tB ∈ {'N','T','C'}`, or one of the LinearAlgebra wrapper chars `{'S','s','H','h'}`
applying a Symmetric/Hermitian view of the operand (upper/lowercase selects the stored
triangle). Backs the `:native`/`:auto` matmul paths (`kernel=:auto`, picking the
matrix-vector kernels for single-column products they support, then the tensor or the simd
kernel, or GPUArrays' generic kernels for operands that none supports) and
the `:simd`/`:tensor` paths, which set `kernel` to force a specific kernel. Forcing a
kernel that cannot handle the operands is the caller's responsibility (see
`supports_simd_matmul`/`supports_tensor_matmul`). All kernels handle every operand char:
the simd kernel and the generic ones gather elementwise through `opelem`, and the tensor
kernel packs the operands it can't read in place through it. `relaxed=true` permits reduced
`Float32` precision, as [`Metal.matmul_precision`](@ref) does; only the tensor kernel makes
use of it, the others compute at full precision.
"""
function gemm!(C::MtlMatrixOperand, tA::Char, tB::Char,
               A::MtlMatrixOperand, B::MtlMatrixOperand,
               alpha::Number, beta::Number; kernel::Symbol = :auto, relaxed::Bool = false)
    M = size(C, 1); N = size(C, 2)
    K = contraction_length(tA, A)
    alpha, beta = device_scalar(alpha), device_scalar(beta)

    # nothing to compute
    (M == 0 || N == 0) && return C

    # no contribution from A·B (empty contraction, or α = 0 which LinearAlgebra
    # defines as never reading A·B): C = β·C
    if K == 0 || iszero(alpha)
        if iszero(beta)
            fill!(C, zero(eltype(C)))
        elseif !isone(beta)
            C .*= beta
        end
        return C
    end

    # `:auto` picks the matrix-vector kernels for products with a single column, the Metal 4
    # tensor-ops fast path when the device and operands allow it, then the portable simdgroup
    # kernel for floats, then GPUArrays' generic kernels; an explicit `kernel` forces the tensor
    # or the simdgroup one.
    gemv = kernel === :auto ? gemv_operands(C, A, B, tA, tB) : nothing
    if gemv !== nothing
        gemv_native!(gemv, alpha, beta)
    elseif kernel === :tensor
        supports_tensor_matmul(C, A, B, tA, tB, alpha, beta) ||
            error("tensor-ops GEMM is not supported for these operands")
        gemm_tensor!(C, A, B, alpha, beta, tA, tB; relaxed)
    elseif kernel === :auto && supports_tensor_matmul(C, A, B, tA, tB, alpha, beta)
        gemm_tensor!(C, A, B, alpha, beta, tA, tB; relaxed)
    elseif kernel === :simd || (kernel === :auto && supports_simd_matmul(C, A, B, tA, tB, alpha, beta))
        gemm_simd!(C, A, B, alpha, beta, tA, tB)
    elseif kernel === :auto
        generic_matmul!(C, tA, tB, A, B, alpha, beta)
    else
        throw(ArgumentError("unknown GEMM kernel `:$kernel`"))
    end
    return C
end

# matrix-vector multiply as a single-column GEMM, which `gemm!` runs with the matrix-vector
# kernels where they apply
function gemv!(C::MtlVector, tA::Char, A::MtlMatrix, B::MtlVector,
               alpha::Number, beta::Number; kernel::Symbol = :auto, relaxed::Bool = false)
    Cm = reshape(C, length(C), 1)
    Bm = reshape(B, length(B), 1)
    gemm!(Cm, tA, 'N', A, Bm, alpha, beta; kernel, relaxed)
    return C
end
