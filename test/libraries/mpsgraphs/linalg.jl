const FCs = ((identity, 'N'), (transpose, 'T'), (adjoint, 'C'))
alphabeta(::Type{T}) where T <: Complex = one(T) + 1im
alphabeta(::Type{T}) where T <: Real = one(T)

@testset "asynchronous execution ordering" begin
    N = 32
    a = rand(Float32, N, N) ./ N
    b = rand(Float32, N, N) ./ N

    buf_a = MtlArray(a)
    buf_b = MtlArray(b)
    buf_c = similar(buf_a)
    buf_d = similar(buf_a)
    buf_e = similar(buf_a)

    # Exercise both MPSGraph -> kernel and kernel -> MPSGraph dependencies.
    MPSGraphs.matmul!(buf_c, buf_a, buf_b)
    buf_d .= 2f0 .* buf_c .+ 1f0
    MPSGraphs.matmul!(buf_e, buf_d, buf_b)
    buf_e .+= 3f0

    @test Array(buf_e) ≈ (2f0 .* (a * b) .+ 1f0) * b .+ 3f0
end

@testset "mixed-precision matrix matrix multiplication" begin
    N = 10
    rows_a = N
    cols_a = N

    rows_b = N
    cols_b = N

    rows_c = rows_a
    cols_c = cols_b

    @testset "$(input_jl_type) => $accum_jl_type" for (input_jl_type, accum_jl_type) in MPSGraphs.MPSGRAPH_VALID_MATMUL_TYPES
        alpha = alphabeta(input_jl_type)
        beta  = alphabeta(accum_jl_type)

        @testset "$fA, $fB" for (fA,tA) in FCs, (fB,tB) in FCs
            arr_a = rand(input_jl_type, (rows_a, cols_a))
            arr_b = rand(input_jl_type, (rows_b, cols_b))
            arr_c = zeros(accum_jl_type, (rows_c, cols_c))

            buf_a = MtlArray{input_jl_type}(arr_a)
            buf_b = MtlArray{input_jl_type}(arr_b)
            buf_c = MtlArray{accum_jl_type}(arr_c)

            truth_c = (alpha .* accum_jl_type.(fA(arr_a))) * accum_jl_type.(fB(arr_b)) .+ (beta .* arr_c)

            MPSGraphs.matmul!(buf_c, buf_a, buf_b, alpha, beta; tA, tB)

            @test Array(buf_c) ≈ truth_c
        end
    end
end

@testset "batched matrix matrix multiplication" begin
    M = 8
    N = 7
    P = 9
    batch_size = 3

    getsizes(_tA, _tB) = (_tA == 'N' ? (M, N) : (N, M)), (_tB == 'N' ? (N, P) : (P, N)), (M, P)

    @testset "$(input_jl_type) => $accum_jl_type" for (input_jl_type, accum_jl_type) in MPSGraphs.MPSGRAPH_VALID_MATMUL_TYPES
        alpha = alphabeta(input_jl_type)
        beta  = alphabeta(accum_jl_type)

        @testset "$fA, $fB" for (fA,tA) in FCs, (fB,tB) in FCs
            (rows_a, cols_a), (rows_b, cols_b), (rows_c, cols_c) = getsizes(tA, tB)

            arr_a = rand(input_jl_type, (rows_a, cols_a, batch_size))
            arr_b = rand(input_jl_type, (rows_b, cols_b, batch_size))
            arr_c = zeros(accum_jl_type, (rows_c, cols_c, batch_size))

            buf_a = MtlArray{input_jl_type}(arr_a)
            buf_b = MtlArray{input_jl_type}(arr_b)
            buf_c = MtlArray{accum_jl_type}(arr_c)
            truth_c = zeros(accum_jl_type, (rows_c, cols_c, batch_size))
            for i in 1:batch_size
                @views truth_c[:, :, i] = (alpha .* accum_jl_type.(fA(arr_a[:, :, i]))) * accum_jl_type.(fB(arr_b[:, :, i])) .+ (beta .* arr_c[:, :, i])
            end

            MPSGraphs.matmul!(buf_c, buf_a, buf_b, alpha, beta; tA, tB)

            @test Array(buf_c) ≈ truth_c
        end
    end
end

@testset "batched matrix matrix multiplication with a single-matrix operand" begin
    M = 8
    N = 7
    P = 9
    batch_size = 3

    getsizes(_tA, _tB) = (_tA == 'N' ? (M, N) : (N, M)), (_tB == 'N' ? (N, P) : (P, N)), (M, P)

    @testset "$(input_jl_type) => $accum_jl_type" for (input_jl_type, accum_jl_type) in MPSGraphs.MPSGRAPH_VALID_MATMUL_TYPES
        alpha = alphabeta(input_jl_type)
        beta  = alphabeta(accum_jl_type)

        @testset "$fA, $fB, batches $batch_a and $batch_b" for (fA,tA) in FCs, (fB,tB) in FCs,
                (batch_a, batch_b) in ((batch_size, 1), (1, batch_size))
            (rows_a, cols_a), (rows_b, cols_b), (rows_c, cols_c) = getsizes(tA, tB)

            arr_a = rand(input_jl_type, (rows_a, cols_a, batch_a))
            arr_b = rand(input_jl_type, (rows_b, cols_b, batch_b))
            arr_c = rand(accum_jl_type, (rows_c, cols_c, batch_size))

            buf_a = MtlArray{input_jl_type}(arr_a)
            buf_b = MtlArray{input_jl_type}(arr_b)
            buf_c = MtlArray{accum_jl_type}(arr_c)
            truth_c = zeros(accum_jl_type, (rows_c, cols_c, batch_size))
            for i in 1:batch_size
                # the single matrix is reused for every matrix of the other operand
                @views truth_c[:, :, i] = (alpha .* accum_jl_type.(fA(arr_a[:, :, min(i, batch_a)]))) * accum_jl_type.(fB(arr_b[:, :, min(i, batch_b)])) .+ (beta .* arr_c[:, :, i])
            end

            @test MPSGraphs.supports(MPSGraphs.matmul!, buf_c, buf_a, buf_b, alpha, beta; tA, tB)
            MPSGraphs.matmul!(buf_c, buf_a, buf_b, alpha, beta; tA, tB)

            @test Array(buf_c) ≈ truth_c
        end
    end

    # β = 0 doesn't read C, so the product alone has to span the batch
    a = rand(Float32, M, N, 1)
    b = rand(Float32, N, P, batch_size)
    c = MtlArray(fill(NaN32, M, P, batch_size))
    MPSGraphs.matmul!(c, MtlArray(a), MtlArray(b))
    @test Array(c) ≈ stack(a[:, :, 1] * b[:, :, i] for i in 1:batch_size)
    fill!(c, NaN32)
    MPSGraphs.matmul!(c, MtlArray(permutedims(a, (2, 1, 3))), MtlArray(permutedims(b, (2, 1, 3))); tA='T', tB='T')
    @test Array(c) ≈ stack(a[:, :, 1] * b[:, :, i] for i in 1:batch_size)
end

@testset "mixed-precision matrix vector multiplication" begin
    N = 10
    rows = N
    cols = N

    @testset "$(input_jl_type) => $accum_jl_type" for (input_jl_type, accum_jl_type) in MPSGraphs.MPSGRAPH_VALID_MATVECMUL_TYPES
        alpha = alphabeta(input_jl_type)
        beta  = zero(accum_jl_type)

        @testset "$fA" for (fA,tA) in FCs
            arr_a = rand(input_jl_type, (rows, cols))
            arr_b = rand(input_jl_type, rows)
            arr_c = zeros(accum_jl_type, rows)

            buf_a = MtlArray{input_jl_type}(arr_a)
            buf_b = MtlArray{input_jl_type}(arr_b)
            buf_c = MtlArray{accum_jl_type}(arr_c)

            truth_c = (accum_jl_type(alpha) .* accum_jl_type.(fA(arr_a))) * accum_jl_type.(arr_b) .+ (accum_jl_type(beta) .* arr_c)

            MPSGraphs.matvecmul!(buf_c, buf_a, buf_b, alpha, beta; tA)

            @test Array(buf_c) ≈ truth_c
        end
    end
end

# MPSGraph used to abort the process on M6 for outputs of more than 2^15 elements (#1200)
@testset "long matrix vector multiplication" begin
    M, K = 2^15 + 1, 16
    @testset "$tA" for tA in ('N', 'T')
        A = rand(Float32, tA == 'N' ? (M, K) : (K, M))
        x = rand(Float32, K)
        y = MtlArray{Float32}(undef, M)
        @test MPSGraphs.matvecmul!(y, MtlArray(A), MtlArray(x); tA) === y
        @test Array(y) ≈ (tA == 'N' ? A : transpose(A)) * x
    end
end

# MPSGraph reads past the end of contractions of 2^15-1 or more elements on M1 and M2
@testset "long matmul contraction" begin
    K = 50000
    A = Metal.ones(Float32, K, 256)
    B = Metal.ones(Float32, K, 64)
    C = Metal.zeros(Float32, 256, 64)
    if MTL.supports_family(device(), MTL.MTLGPUFamilyApple9)
        MPSGraphs.matmul!(C, A, B; tA='T')
        @test all(==(K), Array(C))
    else
        @test !MPSGraphs.supports(MPSGraphs.matmul!, C, A, B; tA='T')
        @test_throws ArgumentError MPSGraphs.matmul!(C, A, B; tA='T')
    end
end

@testset "matmul empty and unsupported inputs" begin
    A = MtlArray(rand(Float32, 4, 3))
    B = MtlArray(rand(Float32, 3, 5))
    C = MtlArray(rand(Float32, 4, 5))
    @test MPSGraphs.supports(MPSGraphs.matmul!, C, A, B)
    for (C_, A_, B_, kwargs, E) in (
            (similar(C, 5, 4), A, B, (;), DimensionMismatch),
            (C, A, B, (; tA='T'), DimensionMismatch),
            (C, A, B, (; tA='S'), ArgumentError),
            (similar(C, Int32), MtlArray(rand(Int32, 4, 3)), MtlArray(rand(Int32, 3, 5)), (;), ArgumentError),
            (C, A, MtlArray(rand(Float16, 3, 5)), (;), ArgumentError),
            (MtlArray(rand(Float32, 4, 5, 2)), A, B, (;), ArgumentError),
            # batches only broadcast from a single matrix, and C holds the whole batch
            (similar(C, 4, 5, 3), similar(A, 4, 3, 3), similar(B, 3, 5, 2), (;), DimensionMismatch),
            (similar(C, 4, 5, 2), similar(A, 4, 3, 3), similar(B, 3, 5, 1), (;), DimensionMismatch),
            (similar(C, 4, 5, 1), similar(A, 4, 3, 3), similar(B, 3, 5, 1), (;), DimensionMismatch),
            (similar(C, 4, 5, 3), similar(A, 4, 3, 1), similar(B, 3, 5, 1), (;), DimensionMismatch),
        )
        @test !MPSGraphs.supports(MPSGraphs.matmul!, C_, A_, B_; kwargs...)
        @test_throws E MPSGraphs.matmul!(C_, A_, B_; kwargs...)
    end

    # an empty inner dimension only scales C
    C_host = Array(C)
    MPSGraphs.matmul!(C, similar(A, 4, 0), similar(B, 0, 5), true, 2f0)
    @test Array(C) ≈ 2 .* C_host
    MPSGraphs.matmul!(C, similar(A, 4, 0), similar(B, 0, 5))
    @test all(iszero, Array(C))

    # ... as does an empty inner dimension of a single matrix, while an empty batch is a no-op
    C3 = MtlArray(rand(Float32, 4, 5, 3))
    C3_host = Array(C3)
    @test MPSGraphs.supports(MPSGraphs.matmul!, C3, similar(A, 4, 0, 1), similar(B, 0, 5, 3))
    MPSGraphs.matmul!(C3, similar(A, 4, 0, 1), similar(B, 0, 5, 3), true, 2f0)
    @test Array(C3) ≈ 2 .* C3_host
    C0 = similar(C, 4, 5, 0)
    @test MPSGraphs.matmul!(C0, similar(A, 4, 3, 1), similar(B, 3, 5, 0)) === C0

    y = MtlArray(rand(Float32, 4))
    @test !MPSGraphs.supports(MPSGraphs.matvecmul!, y, A, MtlArray(rand(Float32, 4)))
    @test_throws DimensionMismatch MPSGraphs.matvecmul!(y, A, MtlArray(rand(Float32, 4)))
end

@testset "deprecated graph_matmul!" begin
    A = rand(Float32, 4, 3)
    B = rand(Float32, 4, 5)
    C = MtlArray{Float32}(undef, 3, 5)
    @test_deprecated MPSGraphs.graph_matmul!(C, MtlArray(A), MtlArray(B), true, false, 'T', 'N')
    @test Array(C) ≈ transpose(A) * B
end
