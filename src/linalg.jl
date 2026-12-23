using LinearAlgebra
using LinearAlgebra: MulAddMul, wrap, wrapper_char, _unwrap
using .MPS
using .MPS: MPS_VALID_MATMUL_TYPES, MPS_VALID_MATVECMUL_TYPES, MPSSolveFloat, lu_info

@inline function supports_mps_matmul(A, B, C, valid_types)
    MPS.is_supported(device(C)) &&
        eltype(A) == eltype(B) &&
        (eltype(A), eltype(C)) in valid_types
end

@public matmul_alg

"""
    Metal.matmul_alg

A `ScopedValue` that selects the algorithm `LinearAlgebra.mul!` (and `*`) uses for
`MtlArray` matrix-matrix and matrix-vector products:

- `:auto` (default): on Metal 4 devices (macOS 26 and later), `:native` for the operands
  that the `:tensor` kernel supports, except for the shapes that MPSGraph was measured to
  multiply faster. Of the relaxed `Float32` products on M5 and later GPUs (see
  [`Metal.matmul_precision`](@ref)), these are the ones with at least 256 rows and columns.
  Of all other products, they are many with 17 to 256 columns and at least 4× as many rows,
  and those of more than 64×64 elements with a contraction of at least 8× their larger
  dimension (on M5 and later GPUs, only of more than 1024×1024 elements when both inputs
  take at most 2 bytes per element). On the Pro, Max and Ultra variants of the M1 and M2, the rule for few columns
  applies only when their number isn't a multiple of 16 and there are at most 32768 rows,
  whether or not `A` is transposed; the one for long contractions still applies.
  Elsewhere, MPSGraph where it supports the operands, and `:native` for the rest. On the
  M1 and M2, MPSGraph doesn't support contractions of 32767 or more elements into at least
  16 rows and columns (see [`MPSGraphs.matmul!`](@ref)), so these are always `:native`.
- `:MPSGraph`: [`MPSGraphs.matmul!`](@ref) and [`MPSGraphs.matvecmul!`](@ref).
- `:MPS`: [`MPS.matmul!`](@ref) and [`MPS.matvecmul!`](@ref).
- `:native`: the best of Metal.jl's own kernels for the operands, of `:tensor` and `:simd`,
  or `:GPUArrays` for operands that neither supports. Matrix-vector products of `Float16`,
  `BFloat16` and `Float32` matrices with contiguous columns take dedicated matrix-vector
  kernels.
- `:tensor`: a Metal 4 tensor-operations kernel, on Metal 4 devices, for `Float16`,
  `BFloat16`, `Float32`, `Int8` and `UInt8` inputs with the output types `matmul2d` supports
  for them, as listed in the [Metal Shading Language
  specification](https://developer.apple.com/metal/Metal-Shading-Language-Specification.pdf).
  Any shape, transpose, Symmetric/Hermitian wrapper, view and α/β is handled, except α or
  β that an integer output type can't represent exactly (e.g. fractional ones), and
  matrix-vector products with a row of a matrix. Views with stepped rows or reversed columns
  are copied to a dense matrix first. `BFloat16` needs macOS 26.1 and `UInt8` needs
  macOS 26.4.
- `:simd`: a SIMD-group matrix kernel.
- `:GPUArrays`: the generic GPUArrays.jl kernel, for any element type.

An algorithm that doesn't support the operands throws an error. Set it for a block of code
with `with`, from `Base.ScopedValues` (on Julia 1.10, from the ScopedValues.jl package):

```julia
using LinearAlgebra, Base.ScopedValues
A = Metal.rand(Float32, 64, 64); B = Metal.rand(Float32, 64, 64)
C = with(Metal.matmul_alg => :MPS) do
    A * B
end
```
"""
const matmul_alg = ScopedValue(:auto)
matmul_alg_error(alg, inT, outT, vec) = error("Matrix-$(vec ? "Vector" : "Matrix") multiplication algorithm `:$alg` is not supported for input eltype $inT and output eltype $outT.")
matmul_alg_invalid(alg, vec) =
    error(":$alg is not a valid $(vec ? "matvecmul" : "matmul") algorithm. Options are: `:auto`, `:MPS`, `:MPSGraph`, `:GPUArrays`, `:native`, `:simd`, `:tensor`")

# `:scalar` selected a kernel that GPUArrays' generic one has replaced
function selected_matmul_alg()
    alg = matmul_alg[]
    return alg === :scalar ? :GPUArrays : alg
end

@public matmul_precision

"""
    Metal.matmul_precision

A `ScopedValue` that sets how precisely `LinearAlgebra.mul!` (and `*`) has to compute
`MtlArray` matrix-matrix and matrix-vector products:

- `:default`: every algorithm computes at the precision of its operands.
- `:relaxed`: implementations may reduce the precision of `Float32` operands to speed up the
  product, to 10 bits of mantissa instead of 23, like the TF32 format of other GPUs. Only
  `A` and `B` are rounded: the product is accumulated, and scaled by α and β, as precisely
  as with `:default`.

`:relaxed` permits reduced precision, it doesn't demand it. Full precision is always a valid
result, so whether the results change depends on the device, the element types and the
algorithm (see [`Metal.matmul_alg`](@ref)). Currently, MPSGraph (on macOS 26 and later) and
the `:tensor` kernel make use of it, for products of `Float32` matrices on M5 and later
GPUs: on an M6, large products then run 1.5-2.5× faster, with normwise relative errors
around `7e-4` instead of `5e-7` for random inputs of either sign. Other element types,
older GPUs and the other algorithms compute at full precision, and so do the matrix-vector
kernels of `:native`. It also applies to [`MPSGraphs.matmul!`](@ref) and
[`MPSGraphs.matvecmul!`](@ref) when they are called directly.

Set it for a block of code with `with`, like `matmul_alg`:

```julia
using LinearAlgebra, Base.ScopedValues
A = Metal.rand(Float32, 4096, 4096); B = Metal.rand(Float32, 4096, 4096)
C = with(Metal.matmul_precision => :relaxed) do
    A * B
end
```
"""
const matmul_precision = ScopedValue(:default)

# whether products may reduce the precision of `Float32` operands
function relaxed_matmul()
    precision = matmul_precision[]
    precision === :relaxed && return true
    precision === :default && return false
    error(":$precision is not a valid matmul precision. Options are: `:default`, `:relaxed`")
end

# LinearAlgebra's wrapper_char only ever produces 'N'/'T'/'C' or the Symmetric/Hermitian
# wrapper chars 'S'/'s'/'H'/'h', all of which the native GEMM kernels handle (the MPS
# paths only the former). The native paths take them as a `Char`, which normalizes an
# AbstractChar (e.g. a LinearAlgebra.WrapperChar) to the plain Char the kernels specialize on.
@inline is_ntc(t) = (t == 'N') || (t == 'T') || (t == 'C')

# shared native-kernel path: a forced :simd/:tensor kernel must support the operands;
# :native (also when `:auto` picked it) lets gemm! pick the kernel, or GPUArrays' generic one
# if neither does
@inline function native_matmul!(C, tA, tB, A, B, alpha, beta, alg, relaxed)
    cA = Char(tA); cB = Char(tB)
    if alg === :simd
        supports_simd_matmul(C, A, B, cA, cB, alpha, beta) ||
            matmul_alg_error(alg, eltype(A), eltype(C), false)
    elseif alg === :tensor
        supports_tensor_matmul(C, A, B, cA, cB, alpha, beta) ||
            matmul_alg_error(alg, eltype(A), eltype(C), false)
    end
    kernel = alg === :native ? :auto : alg
    gemm!(C, cA, cB, A, B, alpha, beta; kernel, relaxed)
end

# GPUArrays' generic kernels, which need α and β converted like the native kernels do
generic_matmul!(C, tA, tB, A, B, alpha, beta) =
    GPUArrays.generic_matmatmul!(C, wrap(A, tA), wrap(B, tB),
                                 device_scalar(alpha), device_scalar(beta))

# The algorithm `:auto` uses for a product of dense matrices, or of a matrix and a vector:
# Metal.jl's kernels when the tensor-ops path supports the operands (on Metal 4 devices),
# unless `mpsgraph_matmul_faster` says MPSGraph is faster for the shape; otherwise MPSGraph
# where it supports the operands, and the native kernels for everything else.
function auto_matmul_alg(C, tA, tB, A, B, alpha, beta, relaxed::Bool)
    cA = Char(tA); cB = Char(tB)
    if supports_tensor_matmul(C, A, B, cA, cB, alpha, beta)
        M, N = size(C, 1), size(C, 2)
        K = contraction_length(cA, A)
        narrow = sizeof(eltype(A)) <= 2 && sizeof(eltype(B)) <= 2
        relaxed &= eltype(A) === Float32 && eltype(B) === Float32
        mpsgraph_matmul_faster(M, N, K; family = gemm_tensor_family(), tier = gemm_tensor_tier(),
                               narrow, transA = cA !== 'N', relaxed) || return :native
    end
    supported = C isa AbstractVector ?
        MPSGraphs.supports(MPSGraphs.matvecmul!, C, A, B, alpha, beta; tA) :
        MPSGraphs.supports(MPSGraphs.matmul!, C, A, B, alpha, beta; tA, tB)
    return supported ? :MPSGraph : :native
end

# Whether MPSGraph computes an M×N×K product (`C` is M×N, the contraction has length K)
# reproducibly faster than the native kernels, for `auto_matmul_alg`. `family` is the Apple
# GPU family, `tier` its size class (see `gemm_tensor_tier`), `narrow` says that both inputs
# take at most 2 bytes per element, `transA` that `A` is read transposed, and `relaxed` that
# the operands are `Float32` ones that may be rounded (see `Metal.matmul_precision`).
#
# The rules come from timing `mul!` end to end, with both algorithms on the same fresh
# allocations, on an M1 (Apple7), M2 (Apple8), M3 Pro (Apple9) and M6 (Apple11) with macOS
# 27: about 170 cases per device (squares from 64 to 4096, rectangles, products with few rows
# or columns, long contractions, transposed operands, α/β and matrix-vector products, in
# `Float32`, `Float16` and `BFloat16`), and 230-350 more around the cases below. Over the
# first set, the native kernels are on average 2-5% slower than the faster of the two, and
# MPSGraph 8-19% (geometric means of the paired ratios); with these rules, `:auto` would be
# 1.5-2.5% slower. The native kernels are faster for most shapes. They have less host
# overhead per call: a loop of small products runs up to 4× faster, and a single one with a
# synchronization up to 1.4×. MPSGraph's matrix-vector products are up to 6× slower for some
# shapes, and abort the process for `Float32` matrices with 65536 rows on the M6. MPSGraph is
# faster for the following, checked in this order:
# - relaxed `Float32` products on the M6 with at least 256 rows and columns, for which it
#   schedules the reduced-precision arithmetic better: by a median of 1.25× over 91 such
#   shapes, 1.1-1.5× for squares of 2048 to 4096, and up to 5× for some long contractions.
#   With fewer rows or columns, the native kernel is faster (median 1.14×). The rules below
#   don't apply to relaxed products there.
# - products with 17 to 256 columns and at least 4× as many rows, unless `A` is transposed
#   (then the native kernel is faster for `Float32` on the M1 and M2, by up to 2.7×, and for
#   2-byte inputs when the number of columns is a multiple of 16; for other 2-byte ones,
#   MPSGraph is faster by 1.05-1.6× on the M1). For `Float32`, by a median of 1.1-1.4× over
#   68 shapes per device, up to 2.5×. For 2-byte inputs, only on the M1 and M2 (up to 3.4×);
#   on the M3 and M6 neither is consistently faster.
# - products of more than 64² elements with a contraction of at least 8× their larger
#   dimension, which the native kernel multiplies more slowly per element: by a median of
#   1.1-1.2× over 48 shapes per device, up to 3.7× (`Float32` 400×120×20000 with a
#   transposed `A` on the M2). Smaller ones split their contraction well enough to be faster
#   with the native kernel (1.2-1.3× for 64×64×65536 on the M1, M2 and M3). So are products
#   of 2-byte inputs on the M5 and M6 with up to 1024² elements: over 52 of them in
#   `Float16`, by 1.9× on average on an M5 and 1.1× on an M6. For larger ones, MPSGraph is 1.2× faster on the M6.
# What the rules get wrong mostly depends erratically on the exact sizes. Some long
# contractions of small products are up to 2× faster with the native kernel on the M1 and M2.
# On the M6, MPSGraph is faster for relaxed products of 128 rows with a long contraction (up
# to 2.3×), for some 2-byte products with few columns (up to 2×), and for `Float16` and
# `BFloat16` 4096² products (1.1-1.2×). On the M3, it is faster for some matrix-vector
# products (up to 1.6×). Families that weren't measured are assumed to be like the M6 when
# they are Apple10 or later (M5 and later GPUs), and like the M3 otherwise.
#
# The M1 and M2 were base chips. On an M2 Max (`applegpu_g14s`), measured the same way over
# 354 cases and 218 more, the same rules hold except for products with few columns: the
# native kernel is faster for them (by a median of 1.1×) when their number of columns is a
# multiple of 16, and slower (1.35-1.55×, up to 2×) otherwise, also with a transposed `A`
# (1.14-1.76×). With more than 32768 rows, MPSGraph gets much slower for them (2.4-4.2×
# slower than native from 49152 rows), which it doesn't on the M1. With these exceptions,
# `:auto` is 3.5-5% slower there than the faster of the two on average; sending all products
# other than matrix-vector ones to MPSGraph, as before these rules, was 10-21% slower (up to
# 2.7× for loops of small products). The other larger chips of those generations (Pro, Max
# and Ultra) are assumed to be like the M2 Max.
function mpsgraph_matmul_faster(M::Integer, N::Integer, K::Integer; family::Integer,
                                tier::Char, narrow::Bool, transA::Bool, relaxed::Bool = false)
    N == 1 && return false
    relaxed && family >= 10 && return min(M, N) >= 256
    few_cols = 16 < N <= 256 && M >= 4N
    if family == 7 || family == 8
        odd = N % 16 != 0
        few_cols && (tier in ('p', 'g') ? !transA || (narrow && odd) : odd && M <= 32768) && return true
    else
        few_cols && !transA && !narrow && return true
    end
    narrow && family >= 10 && M * N <= 1024 * 1024 && return false
    return K >= 8 * max(M, N) && M * N > 64 * 64
end

# a product with an empty dimension is finished before any backend is chosen: MPS asserts on
# zero-sized buffers, and the result does not depend on A or B anyway. C is either empty (M or
# N == 0), or only β applies (K == 0).
function empty_matmul!(C, beta)
    isempty(C) && return C
    beta = device_scalar(beta)
    # broadcast rather than `rmul!`, which doesn't take views of GPU arrays
    iszero(beta) ? fill!(C, zero(eltype(C))) : (C .*= beta)
end

# The dimensions (M, K, N) of `C = op(A)·op(B)`, after checking that they conform and that C
# isn't one of the operands
function checked_matmul_dims(C, tA, tB, A, B)
    mA, nA = LinearAlgebra.lapack_size(tA, A)
    mB, nB = LinearAlgebra.lapack_size(tB, B)
    nA == mB ||
        throw(DimensionMismatch("A has dimensions ($mA,$nA) but B has dimensions ($mB,$nB)"))
    size(C) == (mA, nB) ||
        throw(DimensionMismatch("C has dimensions $(size(C)), should have ($mA,$nB)"))
    (C === A || B === C) &&
        throw(ArgumentError("output matrix must not be aliased with input matrix"))
    return mA, nA, nB
end

function LinearAlgebra.mul!(C::MtlMatrix, tA, tB, A::MtlMatrix, B::MtlMatrix,
                                             alpha::Number, beta::Number)
    any(iszero, checked_matmul_dims(C, tA, tB, A, B)) && return empty_matmul!(C, beta)

    alg = selected_matmul_alg()
    relaxed = relaxed_matmul()
    if alg === :auto
        alg = auto_matmul_alg(C, tA, tB, A, B, alpha, beta, relaxed)
    elseif alg === :MPSGraph
        MPSGraphs.supports(MPSGraphs.matmul!, C, A, B, alpha, beta; tA, tB) ||
            matmul_alg_error(alg, eltype(A), eltype(C), false)
    end
    if alg === :MPSGraph
        MPSGraphs.matmul!(C, A, B, alpha, beta; tA, tB)
    elseif alg === :native || alg === :simd || alg === :tensor
        native_matmul!(C, tA, tB, A, B, alpha, beta, alg, relaxed)
    elseif alg === :MPS
        (is_ntc(tA) && is_ntc(tB) && supports_mps_matmul(A, B, C, MPS_VALID_MATMUL_TYPES)) || matmul_alg_error(alg, eltype(A), eltype(C), false)
        MPS.matmul!(C, A, B, alpha, beta; tA, tB)
    elseif alg === :GPUArrays
        generic_matmul!(C, tA, tB, A, B, alpha, beta)
    else
        matmul_alg_invalid(alg, false)
    end
end

function LinearAlgebra.mul!(C::MtlMatrixOperand, tA, tB,
                                             A::MtlMatrixOperand, B::MtlMatrixOperand,
                                             alpha::Number, beta::Number)
    any(iszero, checked_matmul_dims(C, tA, tB, A, B)) && return empty_matmul!(C, beta)

    alg = selected_matmul_alg()
    relaxed = relaxed_matmul()
    if alg === :native || alg === :auto || alg === :simd || alg === :tensor
        native_matmul!(C, tA, tB, A, B, alpha, beta, alg, relaxed)
    elseif alg === :GPUArrays
        generic_matmul!(C, tA, tB, A, B, alpha, beta)
    elseif alg === :MPS || alg === :MPSGraph
        matmul_alg_error(alg, eltype(A), eltype(C), false)
    else
        matmul_alg_invalid(alg, false)
    end
end

if isdefined(LinearAlgebra, :generic_matmatmul_wrapper!)
    function LinearAlgebra.generic_matmatmul_wrapper!(C::MtlMatrixOperand{T},
                                                      tA::AbstractChar, tB::AbstractChar,
                                                      A::MtlMatrixOperand{T},
                                                      B::MtlMatrixOperand{T},
                                                      alpha::Number, beta::Number,
                                                      val::LinearAlgebra.BlasFlag.SyrkHerkGemm) where {T<:LinearAlgebra.BlasFloat}
        LinearAlgebra.mul!(C, tA, tB, A, B, alpha, beta)
    end
end

function LinearAlgebra.mul!(C::MtlVector, tA::AbstractChar, A::MtlMatrix, B::MtlVector,
                                             alpha::Number, beta::Number)
    mA, nA = LinearAlgebra.lapack_size(tA, A)
    mB = length(B)
    mC = length(C)

    if nA != mB
        throw(DimensionMismatch("A has dimensions ($mA,$nA) but B is a vector of length ($mB)"))
    end
    if mC != mA
        throw(DimensionMismatch("C has length ($mC), should have ($mA)"))
    end

    if B === C
        throw(ArgumentError("output matrix must not be aliased with input matrix"))
    end

    if mA == 0 || nA == 0 || mB == 0
        return empty_matmul!(C, beta)
    end

    alg = selected_matmul_alg()
    relaxed = relaxed_matmul()
    if alg === :auto
        alg = auto_matmul_alg(C, tA, 'N', A, B, alpha, beta, relaxed)
    elseif alg === :MPSGraph
        MPSGraphs.supports(MPSGraphs.matvecmul!, C, A, B, alpha, beta; tA) ||
            matmul_alg_error(alg, eltype(A), eltype(C), true)
    end
    if alg === :MPSGraph
        MPSGraphs.matvecmul!(C, A, B, alpha, beta; tA)
    elseif alg === :native || alg === :simd || alg === :tensor
        # matrix-vector products go through the native gemv; the kernel-forcing algorithms
        # pass through to it
        cA = Char(tA)
        kernel = alg === :native ? :auto : alg
        alg === :simd && (supports_simd_matmul(C, A, B, cA, 'N', alpha, beta) ||
            matmul_alg_error(alg, eltype(A), eltype(C), true))
        alg === :tensor && (supports_tensor_matmul(C, A, B, cA, 'N', alpha, beta) ||
            matmul_alg_error(alg, eltype(A), eltype(C), true))
        gemv!(C, cA, A, B, alpha, beta; kernel, relaxed)
    elseif alg === :MPS
        (is_ntc(tA) && supports_mps_matmul(A, B, C, MPS_VALID_MATVECMUL_TYPES)) || matmul_alg_error(alg, eltype(A), eltype(C), true)
        MPS.matvecmul!(C, A, B, alpha, beta; tA)
    elseif alg === :GPUArrays
        generic_matmul!(C, tA, 'N', A, B, alpha, beta)
    else
        matmul_alg_invalid(alg, true)
    end
end

## products with views

# GPUArrays intercepts products involving a strided view before LinearAlgebra's BLAS dispatch,
# and sends those that aren't valid BLAS operands (stepped rows, reversed columns, Symmetric or
# Hermitian views, products with a vector) to its generic kernel. The native kernels take any
# range view, so intercept products of Metal operands first to keep `matmul_alg` in effect.

const MtlVectorRangeView{T} =
    SubArray{T,1,<:MtlArray{T},<:Tuple{Vararg{Union{Base.RangeIndex,Base.ReshapedUnitRange}}}}
const MtlVectorOperand{T} = Union{MtlVector{T},MtlVectorRangeView{T}}
const MtlWrappedMatrixOperand{T} = Union{
    MtlMatrixOperand{T},
    Adjoint{T,<:MtlMatrixOperand{T}},
    Transpose{T,<:MtlMatrixOperand{T}},
    Symmetric{T,<:MtlMatrixOperand{T}},
    Hermitian{T,<:MtlMatrixOperand{T}},
}

has_view(As...) = any(A -> _unwrap(A) isa SubArray, As)

# the vector as an n×1 matrix operand over the same memory, or `nothing` if it has no
# such range view (e.g. a row of a matrix)
as_column(v::MtlVector) = reshape(v, :, 1)
as_column(v::SubArray{<:Any,1,<:MtlArray,<:Tuple{AbstractRange}}) =
    view(reshape(parent(v), :, 1), only(parentindices(v)), 1:1)
function as_column(v::SubArray{<:Any,1,<:MtlMatrix,<:Tuple{AbstractRange,Integer}})
    i, j = parentindices(v)
    view(parent(v), i, j:j)
end
as_column(v) = nothing

# matrix-vector products with a view, as a GEMM with single-column operands; dense ones take
# the `mul!` method above
function view_matvecmul!(C, tA, A, B, alpha, beta)
    mA, nA = LinearAlgebra.lapack_size(tA, A)
    nA == length(B) ||
        throw(DimensionMismatch("A has dimensions ($mA,$nA) but B is a vector of length ($(length(B)))"))
    length(C) == mA || throw(DimensionMismatch("C has length ($(length(C))), should have ($mA)"))
    (mA == 0 || nA == 0) && return empty_matmul!(C, beta)

    alg = selected_matmul_alg()
    relaxed_matmul() # (only to reject invalid values on every path)
    if alg === :native || alg === :auto || alg === :simd || alg === :tensor
        Cm, Bm = as_column(C), as_column(B)
        if Cm !== nothing && Bm !== nothing
            LinearAlgebra.mul!(Cm, tA, 'N', A, Bm, alpha, beta)
        elseif alg === :native || alg === :auto
            # there is no column view for the native kernels to take
            generic_matmul!(C, tA, 'N', A, B, alpha, beta)
        else
            matmul_alg_error(alg, eltype(A), eltype(C), true)
        end
    elseif alg === :GPUArrays
        generic_matmul!(C, tA, 'N', A, B, alpha, beta)
    elseif alg === :MPS || alg === :MPSGraph
        matmul_alg_error(alg, eltype(A), eltype(C), true)
    else
        matmul_alg_invalid(alg, true)
    end
    return C
end

# GPUArrays intercepts the 5-argument `mul!` on Julia 1.10, and `_mul!` (where LinearAlgebra
# unwraps the operands) on later versions; products without views keep LinearAlgebra's
# implementation, as they do there
const intercepted_mul! = VERSION < v"1.11" ? LinearAlgebra.mul! : LinearAlgebra._mul!

@eval begin
    @inline function LinearAlgebra.$(nameof(intercepted_mul!))(
            C::MtlMatrixOperand, A::MtlWrappedMatrixOperand, B::MtlWrappedMatrixOperand,
            alpha::Number, beta::Number)
        has_view(C, A, B) || return invoke(intercepted_mul!,
            Tuple{AbstractMatrix,AbstractVecOrMat,AbstractVecOrMat,Number,Number},
            C, A, B, alpha, beta)
        LinearAlgebra.mul!(C, wrapper_char(A), wrapper_char(B), _unwrap(A), _unwrap(B),
                           alpha, beta)
    end

    @inline function LinearAlgebra.$(nameof(intercepted_mul!))(
            C::MtlVectorOperand, A::MtlWrappedMatrixOperand, B::MtlVectorOperand,
            alpha::Number, beta::Number)
        has_view(C, A, B) || return invoke(intercepted_mul!,
            Tuple{AbstractVector,AbstractVecOrMat,AbstractVector,Number,Number},
            C, A, B, alpha, beta)
        view_matvecmul!(C, wrapper_char(A), _unwrap(A), B, alpha, beta)
    end
end

# Julia < 1.13 dispatches on the non-public `generic_matvecmul!` and `generic_matmatmul!`,
# which JuliaLang/LinearAlgebra.jl#1671 superseded by the `mul!` methods above. Forward from
# the old names, both the alpha/beta variants (1.12) and the ones taking a final MulAddMul
# (1.10 and 1.11).
@static if VERSION < v"1.13.0-rc4"
    LinearAlgebra.generic_matvecmul!(C::MtlVector, tA::AbstractChar, A::MtlMatrix, B::MtlVector, alpha::Number, beta::Number) =
        LinearAlgebra.mul!(C, tA, A, B, alpha, beta)
    LinearAlgebra.generic_matvecmul!(C::MtlVector, tA::AbstractChar, A::MtlMatrix, B::MtlVector, _add::MulAddMul) =
        LinearAlgebra.mul!(C, tA, A, B, _add.alpha, _add.beta)
    for T in (:MtlMatrix, :MtlMatrixOperand)
        @eval begin
            LinearAlgebra.generic_matmatmul!(C::$T, tA, tB, A::$T, B::$T, alpha::Number, beta::Number) =
                LinearAlgebra.mul!(C, tA, tB, A, B, alpha, beta)
            LinearAlgebra.generic_matmatmul!(C::$T, tA, tB, A::$T, B::$T, _add::MulAddMul) =
                LinearAlgebra.mul!(C, tA, tB, A, B, _add.alpha, _add.beta)
        end
    end
end

@inline checkpositivedefinite(status) =
    status != MPS.MPSMatrixDecompositionStatusNonPositiveDefinite || throw(PosDefException(status))

# GPU-compatible accessors of the LU decomposition properties
function Base.getproperty(F::LU{T, <:MtlMatrix}, d::Symbol) where {T}
    m, n = size(F)
    if d === :L
        L = tril!(getfield(F, :factors)[1:m, 1:min(m, n)])
        L[1:m+1:end] .= one(T)
        return L
    else
        invoke(getproperty, Tuple{LU{T}, Symbol}, F, d)
    end
end

# Metal's pivoting sequence needs to be iterated sequentially...
# TODO: figure out a GPU-compatible way to get the permutation matrix
LinearAlgebra.ipiv2perm(v::MtlVector, maxi::Integer) =
    LinearAlgebra.ipiv2perm(Array(v), maxi)
LinearAlgebra.ipiv2perm(v::MtlVector{<:Any, CPUStorage}, maxi::Integer) =
    LinearAlgebra.ipiv2perm(unsafe_wrap(Array, v), maxi)

function LinearAlgebra.lu(A::MtlMatrix{T};
                                           check::Bool = true) where {T <: MPSSolveFloat}
    M, N = size(A)
    # MPS aborts on empty matrices
    (M == 0 || N == 0) && return LinearAlgebra.LU(similar(A), similar(A, UInt32, 0), 0)
    dev = device()
    queue = global_queue(dev)

    At = MtlMatrix{T, PrivateStorage}(undef, (N, M))
    mps_a = MPSMatrix(A)
    mps_at = MPSMatrix(At)

    cmdbuf = MPSCommandBuffer(queue) do cbuf
        kernel = MPSMatrixCopy(dev, N, M, false, true)
        descriptor = MPSMatrixCopyDescriptor(mps_a, mps_at)
        encode!(cbuf, kernel, descriptor)
    end

    P = similar(A, UInt32, 1, min(N, M))
    status = MtlArray{MPS.MPSMatrixDecompositionStatus, 0, SharedStorage}(undef)

    commitAndContinue!(cmdbuf) do cbuf
        mps_p = MPSMatrix(P)
        kernel = MPSMatrixDecompositionLU(dev, M, N)
        encode!(cbuf, kernel, mps_at, mps_at, mps_p, status)
    end

    B = similar(A, M, N)

    commit!(cmdbuf) do cbuf
        mps_b = MPSMatrix(B)
        kernel = MPSMatrixCopy(dev, M, N, false, true)
        descriptor = MPSMatrixCopyDescriptor(mps_at, mps_b)
        encode!(cbuf, kernel, descriptor)
    end

    p = vec(P) .+ UInt32(1)

    synchronize(cmdbuf)

    info = lu_info(status[], B)
    check && LinearAlgebra.checknonsingular(info)

    return LinearAlgebra.LU(B, p, info)
end

function check_lu_success(info, allowsingular)
    if VERSION >= v"1.11.0-DEV.1535"
        if info < 0 # zero pivot error from unpivoted LU
            LinearAlgebra.checknozeropivot(-info)
        else
            allowsingular || LinearAlgebra.checknonsingular(info)
        end
    else
        LinearAlgebra.checknonsingular(info)
    end
end

# TODO: dispatch on pivot strategy
function LinearAlgebra.lu!(A::MtlMatrix{T};
                                            check::Bool = true,
                                            allowsingular::Bool = false) where {T <: MPSSolveFloat}
    M, N = size(A)
    # MPS aborts on empty matrices
    (M == 0 || N == 0) && return LinearAlgebra.LU(A, similar(A, UInt32, 0), 0)
    dev = device()
    queue = global_queue(dev)

    At = MtlMatrix{T, PrivateStorage}(undef, (N, M))
    mps_a = MPSMatrix(A)
    mps_at = MPSMatrix(At)

    cmdbuf = MPSCommandBuffer(queue) do cbuf
        kernel = MPSMatrixCopy(dev, N, M, false, true)
        descriptor = MPSMatrixCopyDescriptor(mps_a, mps_at)
        encode!(cbuf, kernel, descriptor)
    end

    P = similar(A, UInt32, 1, min(N, M))
    status = MtlArray{MPS.MPSMatrixDecompositionStatus, 0, SharedStorage}(undef)

    commitAndContinue!(cmdbuf) do cbuf
        mps_p = MPSMatrix(P)
        kernel = MPSMatrixDecompositionLU(dev, M, N)
        encode!(cbuf, kernel, mps_at, mps_at, mps_p, status)
    end

    commit!(cmdbuf) do cbuf
        kernel = MPSMatrixCopy(dev, M, N, false, true)
        descriptor = MPSMatrixCopyDescriptor(mps_at, mps_a)
        encode!(cbuf, kernel, descriptor)
    end

    p = vec(P) .+ UInt32(1)

    synchronize(cmdbuf)

    info = lu_info(status[], A)
    check && check_lu_success(info, allowsingular)

    return LinearAlgebra.LU(A, p, info)
end

function Base.:\(A::MtlMatrix{T}, B::MtlVecOrMat{T}) where {T<:MPSSolveFloat}
    if size(A, 1) == size(A, 2)
        return MPS.solve_lu(A, B)
    else
        return invoke(Base.:\, Tuple{AbstractMatrix, AbstractVecOrMat}, A, B)
    end
end

function LinearAlgebra.ldiv!(F::LU{T,<:MtlMatrix{T}},
                             B::MtlVecOrMat{T}) where {T<:MPSSolveFloat}
    return MPS.solve_lu(F, B)
end

function Base.:\(F::LU{T,<:MtlMatrix{T}},
                 B::MtlVecOrMat{T}) where {T<:MPSSolveFloat}
    return ldiv!(F, copy(B))
end

function LinearAlgebra.cholesky!(A::MtlMatrix{T},
                                 ::LinearAlgebra.NoPivot=LinearAlgebra.NoPivot();
                                 check::Bool=true) where {T<:MPSSolveFloat}
    factors, info = MPS.decompose_cholesky!(A; uplo='U')
    check && checkpositivedefinite(info)
    return LinearAlgebra.Cholesky(factors, 'U', info)
end

function LinearAlgebra.cholesky(A::MtlMatrix{T},
                                ::LinearAlgebra.NoPivot=LinearAlgebra.NoPivot();
                                check::Bool=true) where {T<:MPSSolveFloat}
    return cholesky!(copy(A), LinearAlgebra.NoPivot(); check)
end

for wrapper in (:Symmetric, :Hermitian)
    @eval begin
        function LinearAlgebra.cholesky!(A::$wrapper{T,<:MtlMatrix{T}},
                                         ::LinearAlgebra.NoPivot=LinearAlgebra.NoPivot();
                                         check::Bool=true) where {T<:MPSSolveFloat}
            factors, info = MPS.decompose_cholesky!(parent(A); uplo=A.uplo)
            check && checkpositivedefinite(info)
            return LinearAlgebra.Cholesky(factors, A.uplo, info)
        end

        function LinearAlgebra.cholesky(A::$wrapper{T,<:MtlMatrix{T}},
                                        ::LinearAlgebra.NoPivot=LinearAlgebra.NoPivot();
                                        check::Bool=true) where {T<:MPSSolveFloat}
            factors, info = MPS.decompose_cholesky(parent(A); uplo=A.uplo)
            check && checkpositivedefinite(info)
            return LinearAlgebra.Cholesky(factors, A.uplo, info)
        end
    end
end

function LinearAlgebra.ldiv!(C::Cholesky{T,<:MtlMatrix{T}},
                             B::MtlVecOrMat{T}) where {T<:MPSSolveFloat}
    return MPS.solve_cholesky(C, B)
end

function Base.:\(C::Cholesky{T,<:MtlMatrix{T}},
                 B::MtlVecOrMat{T}) where {T<:MPSSolveFloat}
    return ldiv!(C, copy(B))
end

@inline function triangular_upper(uplo::AbstractChar)
    uplo == 'U' && return true
    uplo == 'L' && return false
    throw(ArgumentError("invalid triangular storage: $uplo"))
end

@inline function triangular_unit(diag::AbstractChar)
    diag == 'U' && return true
    diag == 'N' && return false
    throw(ArgumentError("invalid triangular diagonal: $diag"))
end

@inline function triangular_transpose(tfun::Function)
    tfun === identity && return false
    (tfun === transpose || tfun === adjoint) && return true
    throw(ArgumentError("unsupported triangular operation"))
end

function LinearAlgebra.generic_trimatdiv!(C::MtlVecOrMat{T}, uploc, isunitc,
                                          tfun::Function, A::MtlMatrix{T},
                                          B::MtlVecOrMat{T}) where {T<:MPSSolveFloat}
    return MPS.solve_triangular(A, B; upper=triangular_upper(uploc),
                                unit=triangular_unit(isunitc),
                                transpose=triangular_transpose(tfun), out=C)
end

function LinearAlgebra.generic_mattridiv!(C::MtlMatrix{T}, uploc, isunitc,
                                          tfun::Function, A::MtlMatrix{T},
                                          B::MtlMatrix{T}) where {T<:MPSSolveFloat}
    return MPS.solve_triangular(B, A; upper=triangular_upper(uploc),
                                unit=triangular_unit(isunitc),
                                transpose=triangular_transpose(tfun),
                                right=true, out=C)
end

for (triangle, upper, unit) in ((:UpperTriangular, true, false),
                                (:UnitUpperTriangular, true, true),
                                (:LowerTriangular, false, false),
                                (:UnitLowerTriangular, false, true))
    @eval begin
        function LinearAlgebra.ldiv!(A::$triangle{T,<:MtlMatrix{T}},
                                     B::MtlVecOrMat{T}) where {T<:MPSSolveFloat}
            return MPS.solve_triangular(parent(A), B; upper=$upper, unit=$unit)
        end

        function Base.:\(A::$triangle{T,<:MtlMatrix{T}},
                         B::MtlVecOrMat{T}) where {T<:MPSSolveFloat}
            return ldiv!(A, copy(B))
        end

        function LinearAlgebra.rdiv!(B::MtlMatrix{T},
                                     A::$triangle{T,<:MtlMatrix{T}}) where {T<:MPSSolveFloat}
            return MPS.solve_triangular(parent(A), B; upper=$upper, unit=$unit,
                                        right=true)
        end

        function LinearAlgebra.rdiv!(B::MtlMatrix{T},
                                     A::$triangle{T,<:Union{Transpose{T,<:MtlMatrix{T}},
                                                            Adjoint{T,<:MtlMatrix{T}}}}) where {T<:MPSSolveFloat}
            return MPS.solve_triangular(parent(parent(A)), B; upper=$(!upper),
                                        unit=$unit, transpose=true, right=true)
        end
    end
end

function lu_pivot_sign(ipiv::MtlVector)
    return isodd(count(ipiv .!= (1:length(ipiv)))) ? -1 : 1
end

function metal_identity(A::MtlMatrix{T,S}, n::Integer) where {T,S}
    return MtlMatrix{T,S}(I, n, n)
end

function LinearAlgebra.det(F::LU{T,<:MtlMatrix{T}}) where {T<:MPSSolveFloat}
    LinearAlgebra.checksquare(F.factors)
    LinearAlgebra.issuccess(F) || return zero(T)
    return prod(diag(F.factors)) * T(lu_pivot_sign(F.ipiv))
end

function LinearAlgebra.logabsdet(F::LU{T,<:MtlMatrix{T}}) where {T<:MPSSolveFloat}
    LinearAlgebra.checksquare(F.factors)
    LinearAlgebra.issuccess(F) || return (log(zero(T)), zero(T))
    d = diag(F.factors)
    return (mapreduce(x -> log(abs(x)), +, d), prod(sign, d) * T(lu_pivot_sign(F.ipiv)))
end

function LinearAlgebra.logdet(F::LU{T,<:MtlMatrix{T}}) where {T<:MPSSolveFloat}
    logabs, sgndet = logabsdet(F)
    return logabs + log(sgndet)
end

function LinearAlgebra.det(C::Cholesky{T,<:MtlMatrix{T}}) where {T<:MPSSolveFloat}
    LinearAlgebra.checksquare(C.factors)
    LinearAlgebra.issuccess(C) || return zero(T)
    return prod(abs2, diag(C.factors))
end

function LinearAlgebra.logdet(C::Cholesky{T,<:MtlMatrix{T}}) where {T<:MPSSolveFloat}
    LinearAlgebra.checksquare(C.factors)
    LinearAlgebra.issuccess(C) || return log(zero(T))
    return 2 * mapreduce(log, +, diag(C.factors))
end

function LinearAlgebra.logabsdet(C::Cholesky{T,<:MtlMatrix{T}}) where {T<:MPSSolveFloat}
    return (logdet(C), one(T))
end

for op in (:det, :logabsdet, :logdet)
    @eval function LinearAlgebra.$op(A::MtlMatrix{T}) where {T<:MPSSolveFloat}
        LinearAlgebra.checksquare(A)
        return LinearAlgebra.$op(lu(A; check=false))
    end
end

function LinearAlgebra.inv(A::MtlMatrix{T}) where {T<:MPSSolveFloat}
    n = LinearAlgebra.checksquare(A)
    return A \ metal_identity(A, n)
end

for factorization in (:LU, :Cholesky)
    @eval function LinearAlgebra.inv(F::$factorization{T,<:MtlMatrix{T}}) where {T<:MPSSolveFloat}
        n = LinearAlgebra.checksquare(F.factors)
        return ldiv!(F, metal_identity(F.factors, n))
    end
end
