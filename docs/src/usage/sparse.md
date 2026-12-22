# Sparse arrays

Metal.jl supports sparse vectors, and sparse matrices in compressed sparse row (CSR), compressed
sparse column (CSC) and coordinate (COO) format.

## Moving sparse arrays to the GPU

Use `mtl` to transfer a `SparseVector` or `SparseMatrixCSC` to the GPU. Matrices become CSR.
`mtl` uses `Int32` indices when they fit, and converts the stored values like it does for dense
arrays, e.g., from `Float64` to `Float32`:

```julia
using Metal, SparseArrays

A = sprand(1_000, 1_000, 0.01)     # SparseMatrixCSC{Float64,Int64}
dA = mtl(A)                        # MtlSparseMatrixCSR{Float32,Int32}
dx = mtl(sprand(1_000, 0.1))       # MtlSparseVector{Float32,Int32}
```

Use a constructor to choose the format and types. For sparse input, types that you don't specify
stay as they are. Arithmetic on `Float64` is [emulated](array.md#Float64) and slow, so specify
`Float32` for the matrix above unless you need the precision:

```julia
MtlSparseMatrixCSR{Float32,Int32}(A)
MtlSparseMatrixCSC{Float32}(A)     # keeps the Int64 indices
MtlSparseMatrixCOO{Float32}(A)
```

Use `adapt` to keep the format and index type of the host array, and optionally convert its values:

```julia
using Adapt

adapt(MtlArray{Float32}, A)                    # MtlSparseMatrixCSC{Float32,Int64}
adapt(MtlArray, sprand(Float32, 10, 10, 0.1))  # MtlSparseMatrixCSC{Float32,Int64}
```

The constructors also convert between sparse formats on the GPU, and make dense arrays sparse by
dropping their zeros. In the other direction, `MtlArray(dA)` makes a dense array on the GPU. To
copy data back to the CPU, use `SparseMatrixCSC(dA)`, `SparseVector(dx)` or `Array(dA)`.

You can also assemble a sparse matrix from coordinates on the GPU. The values of repeated
coordinates are added together. The result is a CSC matrix unless you specify another format:

```julia
rows = MtlArray(Int32[1, 2, 2, 3])
cols = MtlArray(Int32[1, 1, 1, 3])
vals = Metal.rand(Float32, 4)
S = sparse(rows, cols, vals, 3, 3; fmt=:csr)
```

## Operations

Sparse arrays support products with dense and sparse arrays, broadcasting, reductions, and
indexing with ranges:

```julia
using LinearAlgebra

x = Metal.rand(Float32, size(dA, 2))
y = dA * x
mul!(y, dA, x, 2f0, 1f0)           # y = 2 * dA * x + y
dA * dA'
2 .* dA .+ dA
sum(dA; dims=1)
dA[1:10, :]
```

Triangular solves are not supported.

A broadcast over sparse arrays and scalars gives a sparse result if the function preserves zeros.
If it doesn't, or if one of the arguments is a dense array, the result is dense. Sparse results can
contain stored zeros, which `dropzeros!` removes.

You cannot assign individual entries. To change the stored values, modify `nonzeros(dA)`. To
change which entries are stored, assemble a new matrix or use a broadcast.

Kernels can take a sparse matrix and access its buffers. For example, this kernel sums each row of
a CSR matrix:

```julia
function rowsum_kernel(out, A)
    i = thread_position_in_grid().x
    if i <= length(out)
        acc = 0f0
        for k in A.rowPtr[i]:A.rowPtr[i+1]-1
            acc += A.nzVal[k]
        end
        out[i] = acc
    end
    return
end

out = Metal.zeros(Float32, size(dA, 1))
@metal threads=256 groups=cld(length(out), 256) rowsum_kernel(out, dA)
```

## Choosing a format

- **CSR** stores the entries of each row together. Use it for `A * x` and `A * D`, where `x` and
  `D` are dense.
- **CSC** stores the entries of each column together. Use it for `transpose(A) * x` and `D * A`.
- **COO** stores the row and column of each entry. Its entries are in the same order as those of
  CSR, so converting between the two requires no sorting.

Converting between CSR and CSC requires sorting the entries. So does every `transpose(A) * x` with
a CSR matrix, and every `A * x` with a CSC matrix. To repeat a product with the transpose of a CSR
matrix, compute `At = copy(transpose(A))` once and use `At * x`.
