using SparseArrays
using SparseArrays: getcolptr
using GPUArrays
using GPUArrays: GPUSparseMatrixCSC, GPUSparseMatrixCSR
using LinearAlgebra
using StaticArrays

@testset "mtl" begin
    A = sprand(Float64, 10, 8, 0.3)
    dA = mtl(A)
    @test dA isa MtlSparseMatrixCSR{Float32,Int32}
    @test nonzeros(dA) isa MtlVector{Float32,Metal.DefaultStorageMode}
    @test SparseMatrixCSC(dA) ≈ A

    dA = mtl(A; storage=Metal.SharedStorage)
    @test dA.rowPtr isa MtlVector{Int32,Metal.SharedStorage}
    @test nonzeros(dA) isa MtlVector{Float32,Metal.SharedStorage}

    @test mtl(SparseMatrixCSC{Float16}(A)) isa MtlSparseMatrixCSR{Float16,Int32}
    @test mtl(sparse(Int64[1, 2], Int64[1, 2], Int64[3, 4])) isa MtlSparseMatrixCSR{Int64,Int32}

    x = sprand(Float64, 20, 0.3)
    dx = mtl(x)
    @test dx isa MtlSparseVector{Float32,Int32}
    @test SparseVector(dx) ≈ x
end

@testset "adapt" begin
    A = sprand(Float32, 10, 8, 0.3)
    dA = adapt(MtlArray, A)
    @test dA isa MtlSparseMatrixCSC{Float32,Int64}
    @test SparseMatrixCSC(dA) == A
    dA = adapt(MtlArray{Float32,1,Metal.SharedStorage}, A)
    @test dA.colPtr isa MtlVector{Int64,Metal.SharedStorage}
    @test adapt(Array, dA) == A
    @test adapt(MtlSparseMatrixCSR{Float32,Int32}, A) isa MtlSparseMatrixCSR{Float32,Int32}
end

@testset "constructors" begin
    A = sprand(Float32, 10, 8, 0.3)
    for S in (MtlSparseMatrixCSR, MtlSparseMatrixCSC, MtlSparseMatrixCOO)
        dA = S(A)
        @test dA isa S{Float32,Int64}
        @test SparseMatrixCSC(dA) == A
        # Float64 values must be converted before the upload
        dA = S{Float32,Int32}(SparseMatrixCSC{Float64}(A))
        @test dA isa S{Float32,Int32}
        @test SparseMatrixCSC(dA) == A
        @test S{Float32}(SparseMatrixCSC{Float64}(A)) isa S{Float32,Int64}
        @test SparseMatrixCSC(S(MtlArray(Matrix(A)))) == A
        @test S(MtlArray(Matrix(A))) isa S{Float32,Int32}
        @test SparseMatrixCSC(S(mtl(A))) == A
        B = S(GPUArrays.sparse_buffers(dA)..., size(dA))
        @test B isa S{Float32,Int32}
        @test nonzeros(B) === nonzeros(dA)
        @test MtlArray(dA) isa MtlMatrix{Float32}
        @test Array(MtlArray(dA)) == Matrix(A)
        @test MtlArray{Float16}(dA) isa MtlMatrix{Float16}
        @test MtlArray{Float32,2,Metal.SharedStorage}(dA) isa MtlMatrix{Float32,Metal.SharedStorage}
    end
    x = sprand(Float32, 20, 0.3)
    @test MtlSparseVector(x) isa MtlSparseVector{Float32,Int64}
    @test MtlSparseVector{Float32,Int32}(SparseVector{Float64}(x)) isa MtlSparseVector{Float32,Int32}
    @test Array(MtlArray(MtlSparseVector(x))) == Vector(x)
end

@testset "constructors with wrapped host inputs" begin
    A = sprand(Float64, 6, 6, 0.4)
    A32 = SparseMatrixCSC{Float64,Int32}(A)
    for S in (MtlSparseMatrixCSR, MtlSparseMatrixCSC, MtlSparseMatrixCOO)
        for f in (transpose, adjoint, Symmetric, UpperTriangular, X -> view(X, 2:4, :))
            ref = Float32.(Matrix(f(A)))
            for (dA, Ti) in ((S{Float32}(f(A)), Int64), (S{Float32}(f(A32)), Int32),
                             (S{Float32}(f(Matrix(A))), Int32), (S{Float32,Int32}(f(A)), Int32),
                             (S(f(SparseMatrixCSC{Float32}(A))), Int64))
                @test dA isa S{Float32,Ti}
                @test Array(dA) == ref
            end
        end
    end
    for (dx, x) in ((MtlSparseVector(1:3), 1:3), (MtlSparseVector{Float32}(0.0:2.0), 0:2),
                    (MtlSparseVector{Float32}(['A', '\0']), [65, 0]),
                    (MtlSparseVector{Float32}(view(A, :, 2)), Float32.(A[:, 2])))
        @test dx isa MtlSparseVector
        @test Array(dx) == x
    end
end

@testset "banded host matrices" begin
    # the dense equivalent wouldn't fit in memory
    n = 200_000
    for A in (Diagonal(ones(Float32, n)), Bidiagonal(ones(Float32, n), ones(Float32, n - 1), :U),
              SymTridiagonal(ones(Float32, n), ones(Float32, n - 1)))
        dA = MtlSparseMatrixCSR(A)
        @test dA isa MtlSparseMatrixCSR{Float32,Int32}
        @test SparseMatrixCSC(dA) == sparse(A)
    end
    # like for dense input, values are converted first, and zeros are dropped
    @test nnz(MtlSparseMatrixCSR{Float32}(Diagonal(['A', '\0']))) == 1
end

@testset "densify wrapped matrices" begin
    # a nonsymmetric matrix with a complex diagonal, where every wrapper gives another result
    A = sprand(ComplexF32, 6, 6, 0.3) + im * I
    A[1, 2], A[2, 1] = 1 + 2im, 3 + 4im
    for S in (MtlSparseMatrixCSR, MtlSparseMatrixCSC, MtlSparseMatrixCOO)
        for f in (transpose, adjoint, X -> Symmetric(X, :U), X -> Symmetric(X, :L),
                  X -> Hermitian(X, :U), X -> Hermitian(X, :L), UpperTriangular, UnitLowerTriangular,
                  X -> UpperTriangular(X'))
            dB = MtlArray(f(S(A)))
            @test dB isa MtlMatrix{ComplexF32}
            @test Array(dB) == Array(f(A))
        end
        dA = MtlArray{ComplexF32,2,Metal.SharedStorage}(S(A)')
        @test dA isa MtlMatrix{ComplexF32,Metal.SharedStorage}
        @test Array(dA) == Array(A')
        @test MtlArray{ComplexF16}(transpose(S(A))) isa MtlMatrix{ComplexF16}
    end
end

# changing the layout of a matrix must not transpose its elements
@testset "elements of type $E" for E in (SMatrix{2,2,Float32,4}, SMatrix{2,3,Float32,6})
    P = sprand(6, 5, 0.4)
    A = SparseMatrixCSC(size(P)..., getcolptr(P), rowvals(P), [rand(E) for _ in 1:nnz(P)])
    dA = mtl(A)
    @test dA isa MtlSparseMatrixCSR{E,Int32}
    @test SparseMatrixCSC(dA) == A
    @test SparseMatrixCSC(adapt(MtlArray, A)) == A
    x = [rand(SVector{size(E, 2),Float32}) for _ in 1:5]
    @test Array(dA * mtl(x)) ≈ A * x
    for S in (MtlSparseMatrixCSR, MtlSparseMatrixCSC, MtlSparseMatrixCOO)
        dB = S(A)
        @test dB isa S{E}
        @test SparseMatrixCSC(dB) == A
        @test SparseMatrixCSC(S{E,Int32}(A)) == A
        @test SparseMatrixCSC(S(dA)) == A
        @test Array(MtlArray(dB)) == Array(A)
        for f in (transpose, adjoint)
            @test SparseMatrixCSC(S(f(dA))) == copy(f(A))
            @test Array(MtlArray(f(dB))) == Array(f(A))
        end
    end
end

@testset "dense broadcasts into sparse destinations" begin
    A = GPUSparseMatrixCSC(MtlArray(Int32[1,2,3]), MtlArray(Int32[1,2]),
                          MtlArray(Float32[1,2]), (2,2))
    D = MtlArray(ones(Float32,2,2))
    @test_throws ArgumentError copyto!(A, Base.Broadcast.broadcasted(identity,D))
    @test_throws ArgumentError (A .= D)
    @test Array(A) == Float32[1 0; 0 2]
end

@testset "$S with 64-bit pointers and 32-bit indices" for
        (S, Alias) in ((GPUSparseMatrixCSR, MtlSparseMatrixCSR), (GPUSparseMatrixCSC, MtlSparseMatrixCSC))
    H = sprand(Float32, 30, 30, 0.2) + I
    narrow = Alias{Float32,Int32}(H)
    ptr, ind, val = GPUArrays.sparse_buffers(narrow)
    A = S(MtlVector{Int64}(ptr), ind, val, size(H))
    @test narrow isa Alias{Float32,Int32}
    @test !(A isa Alias)

    function matches(B, ref, Tp, Ti=Int32)
        GPUArrays.check_structure(B)
        ptr, ind, _ = GPUArrays.sparse_buffers(B)
        return ptr isa MtlVector{Tp} && ind isa MtlVector{Ti} && SparseMatrixCSC(B) ≈ ref
    end

    x = rand(Float32, 30)
    for op in (identity, transpose)
        @test Array(op(A) * MtlArray(x)) ≈ op(H) * x
    end
    @test matches(A * A, H * H, Int64)
    @test matches(A * narrow, H * H, Int64)
    @test matches(A + A, 2H, Int64)
    @test matches(copy(transpose(A)), transpose(H), Int64)

    # an explicit index type also changes the pointer type
    for D in (MtlSparseMatrixCSC, MtlSparseMatrixCSR)
        @test matches(D(A), H, Int64)
        @test matches(D{Float16}(A), Float16.(H), Int64)
        @test matches(D(adapt(Array, A)), H, Int64)
        dA = D{Float32,Int32}(A)
        @test dA isa D{Float32,Int32}
        @test matches(dA, H, Int32)
    end
    @test matches(mtl(A), H, Int64)

    @test which(MtlArray{Float32,2}, Tuple{typeof(A)}).module === Metal
    @test Array(MtlArray(A)) == H
    @test MtlArray{Float32,2,Metal.SharedStorage}(A) isa MtlMatrix{Float32,Metal.SharedStorage}
end
