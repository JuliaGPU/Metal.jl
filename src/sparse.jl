using SparseArrays
using SparseArrays: getcolptr, nonzeroinds
using GPUArrays: GPUSparseVector, GPUSparseMatrixCSR, GPUSparseMatrixCSC, GPUSparseMatrixCOO

export MtlSparseVector, MtlSparseMatrixCSR, MtlSparseMatrixCSC, MtlSparseMatrixCOO

"""
    MtlSparseVector{Tv,Ti}

A sparse vector on the GPU with values of type `Tv` and indices of type `Ti`.

Use `MtlSparseVector(x)` to convert a dense or sparse vector, `MtlSparseVector{Tv}(x)` to
choose the value type, or `MtlSparseVector{Tv,Ti}(x)` to choose both types. `mtl(x)` also
transfers a host `SparseVector`, using `Int32` indices when they fit.
"""
const MtlSparseVector{Tv,Ti} = GPUSparseVector{Tv,Ti,<:MtlVector{Ti},<:MtlVector{Tv}}

"""
    MtlSparseMatrixCSR{Tv,Ti}

A sparse matrix on the GPU in compressed sparse row format, with values of type `Tv` and row
pointers and column indices of type `Ti`.

Use `MtlSparseMatrixCSR(A)` to convert a dense or sparse matrix, `MtlSparseMatrixCSR{Tv}(A)`
to choose the value type, or `MtlSparseMatrixCSR{Tv,Ti}(A)` to choose both types.

`mtl` transfers a host `SparseMatrixCSC` to this format, in which `A * x` reads each row
directly.

GPUArrays also supports matrices with wider row pointers. They support the same operations, but
fall outside this alias.
"""
const MtlSparseMatrixCSR{Tv,Ti} =
    GPUSparseMatrixCSR{Tv,Ti,<:MtlVector{Ti},<:MtlVector{Ti},<:MtlVector{Tv}}

"""
    MtlSparseMatrixCSC{Tv,Ti}

A sparse matrix on the GPU in compressed sparse column format, the layout of
`SparseMatrixCSC`. It suits `transpose(A) * x` and products with a dense matrix on the left.

See [`MtlSparseMatrixCSR`](@ref) for the constructors.
"""
const MtlSparseMatrixCSC{Tv,Ti} =
    GPUSparseMatrixCSC{Tv,Ti,<:MtlVector{Ti},<:MtlVector{Ti},<:MtlVector{Tv}}

"""
    MtlSparseMatrixCOO{Tv,Ti}

A sparse matrix on the GPU in coordinate format: every stored value has a row and a column
index. Entries are sorted by row, then by column.

See [`MtlSparseMatrixCSR`](@ref) for the constructors.
"""
const MtlSparseMatrixCOO{Tv,Ti} = GPUSparseMatrixCOO{Tv,Ti,<:MtlVector{Ti},<:MtlVector{Tv}}

# Prefer 32-bit indices to avoid 64-bit arithmetic on Apple GPUs.
GPUArrays.sparse_indtype(::Type{<:MtlVector}, ::Type{Ti}, n) where {Ti} =
    n <= typemax(Int32) ? Int32 : Ti

# The last pointer of a compressed matrix is nnz(A) + 1, which has to fit too.
mtl_indtype(A::AbstractSparseArray) =
    GPUArrays.sparse_indtype(MtlVector, SparseArrays.indtype(A), max(size(A)..., nnz(A) + 1))

# The CSC buffers of `permutedims(A)` are the CSR buffers of `A`. (`transpose(A)` would also
# transpose elements that are matrices.)
function Adapt.adapt_structure(to::MtlArrayAdaptor{S}, A::SparseMatrixCSC) where {S}
    Ti = mtl_indtype(A)
    At = permutedims(A, (2, 1))
    GPUSparseMatrixCSR(MtlVector{Ti,S}(getcolptr(At)), MtlVector{Ti,S}(rowvals(At)),
                       adapt(to, nonzeros(At)), size(A))
end
function Adapt.adapt_structure(to::MtlArrayAdaptor{S}, x::SparseVector) where {S}
    Ti = mtl_indtype(x)
    GPUSparseVector(MtlVector{Ti,S}(nonzeroinds(x)), adapt(to, nonzeros(x)), length(x))
end

# Include matrices whose pointers and indices have different types.
const MtlSparseMatrix{Tv,Ti} =
    Union{GPUSparseMatrixCSR{Tv,Ti,<:MtlVector,<:MtlVector{Ti},<:MtlVector{Tv}},
          GPUSparseMatrixCSC{Tv,Ti,<:MtlVector,<:MtlVector{Ti},<:MtlVector{Tv}},
          MtlSparseMatrixCOO{Tv,Ti}}
const MtlSparseWrapped{Tv} =
    Union{Transpose{Tv,<:MtlSparseMatrix}, Adjoint{Tv,<:MtlSparseMatrix},
          Symmetric{Tv,<:MtlSparseMatrix}, Hermitian{Tv,<:MtlSparseMatrix}}
const MtlSparseTriangular{Tv} = LinearAlgebra.UpperOrLowerTriangular{Tv,
    <:Union{MtlSparseMatrix, Transpose{<:Any,<:MtlSparseMatrix}, Adjoint{<:Any,<:MtlSparseMatrix}}}

const BandedMatrix = Union{Diagonal,Bidiagonal,Tridiagonal,SymTridiagonal}

# Convert host input before uploading it, so that a Float32 constructor accepts Float64 values.
function host_convert(::Type{Tv}, ::Type{Ti}, A::AbstractArray{<:Any,N}) where {Tv,Ti,N}
    Adapt.unwrap_type(typeof(A)) <: Union{AbstractGPUArray,GPUArrays.AbstractGPUSparseArray} && return A
    S = A isa Union{SparseMatrixCSC,SparseVector} ? A :
        A isa BandedMatrix ? dropzeros!(sparse(AbstractMatrix{Tv}(A))) :
        sparse(issparse(A) ? A : Array{Tv}(A))
    return N == 1 ? SparseVector{Tv,Ti}(S) : SparseMatrixCSC{Tv,Ti}(S)
end
# Keep the index type of sparse input, also if it is wrapped.
input_indtype(A::AbstractSparseArray) = SparseArrays.indtype(A)
function input_indtype(A::AbstractArray)
    issparse(A) && return input_indtype(parent(A))
    n = A isa BandedMatrix ? 3 * size(A, 1) : length(A)
    return GPUArrays.sparse_indtype(MtlVector, Int, max(size(A)..., n + 1))
end

for (alias, generic) in ((:MtlSparseVector, :GPUSparseVector), (:MtlSparseMatrixCSR, :GPUSparseMatrixCSR),
                         (:MtlSparseMatrixCSC, :GPUSparseMatrixCSC), (:MtlSparseMatrixCOO, :GPUSparseMatrixCOO))
    @eval begin
        $alias(A::AbstractArray) = $alias{eltype(A)}(A)
        $alias{Tv}(A::AbstractArray) where {Tv} =
            $generic{Tv}(adapt(MtlArray, host_convert(Tv, input_indtype(A), A)))
        $alias{Tv,Ti}(A::AbstractArray) where {Tv,Ti} =
            $generic{Tv,Ti}(adapt(MtlArray, host_convert(Tv, Ti, A)))
    end
end
# Buffer constructors borrow their inputs.
for (alias, generic) in ((:MtlSparseMatrixCSR, :GPUSparseMatrixCSR), (:MtlSparseMatrixCSC, :GPUSparseMatrixCSC),
                         (:MtlSparseMatrixCOO, :GPUSparseMatrixCOO))
    @eval $alias(p::MtlVector{Ti}, i::MtlVector{Ti}, v::MtlVector, dims::NTuple{2,Integer}) where {Ti} =
        $generic(p, i, v, dims)
end
MtlSparseVector(i::MtlVector, v::MtlVector, len::Integer) = GPUSparseVector(i, v, len)

# The generic MtlArray constructors would copy through the host. (`sparse` materializes a
# triangular matrix on the device.)
densifiable(A) = A
densifiable(A::MtlSparseTriangular) = sparse(A)
for (N, Sparse) in ((1, :MtlSparseVector), (2, :MtlSparseMatrix), (2, :MtlSparseWrapped),
                    (2, :MtlSparseTriangular))
    @eval begin
        MtlArray{T,$N,S}(A::$Sparse) where {T,S} =
            copyto!(MtlArray{T,$N,S}(undef, size(A)), densifiable(A))
        MtlArray{T,$N,S}(A::$Sparse{T}) where {T,S} =
            copyto!(MtlArray{T,$N,S}(undef, size(A)), densifiable(A))
        MtlArray{T,$N}(A::$Sparse) where {T} = MtlArray{T,$N,DefaultStorageMode}(A)
        MtlArray{T,$N}(A::$Sparse{T}) where {T} = MtlArray{T,$N,DefaultStorageMode}(A)
    end
end
