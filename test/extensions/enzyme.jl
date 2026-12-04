using Enzyme, EnzymeCore
using LinearAlgebra
import KernelAbstractions as KA

@testset "compiler job" begin
    job = EnzymeCore.compiler_job_from_backend(MetalBackend(), typeof(identity), Tuple{Float32})
    @test job isa Metal.GPUCompiler.CompilerJob
    @test job.config.target isa Metal.GPUCompiler.MetalCompilerTarget
end

@testset "make_zero" begin
    x = MtlArray(Float32[1, 2, 3])
    dx = Enzyme.make_zero(x)
    @test dx isa MtlArray{Float32}
    @test dx !== x
    @test Array(dx) == zeros(Float32, 3)

    Enzyme.make_zero!(x)
    @test Array(x) == zeros(Float32, 3)
end

struct Pair2
    a::Float32
    b::Int32
end

@testset "allocation" begin
    alloc(n) = MtlArray{Float32}(undef, n)

    res = autodiff(ForwardWithPrimal, alloc, Duplicated, Const(4))
    shadow, primal = res
    @test primal isa MtlVector{Float32} && length(primal) == 4
    @test shadow isa MtlVector{Float32} && shadow !== primal
    @test Array(shadow) == zeros(Float32, 4)

    fwd, rev = autodiff_thunk(ReverseSplitWithPrimal, Const{typeof(alloc)}, Duplicated,
                              Const{Int})
    tape, primal, shadow = fwd(Const(alloc), Const(4))
    @test primal isa MtlVector{Float32} && length(primal) == 4
    @test shadow isa MtlVector{Float32} && shadow !== primal
    @test Array(shadow) == zeros(Float32, 4)
    @test rev(Const(alloc), Const(4), tape) == ((nothing,),)

    # the shadow of an element type without `zero` is zeroed bytewise
    allocs(n) = MtlArray{Pair2}(undef, n)
    shadow, primal = autodiff(ForwardWithPrimal, allocs, Duplicated, Const(2))
    @test shadow isa MtlVector{Pair2} && shadow !== primal
    @test Array(shadow) == fill(Pair2(0, 0), 2)
end

@testset "sum" begin
    x = MtlArray(Float32[1, 2, 3])
    dx = MtlArray(Float32[1, 1, 1])
    @test only(autodiff(Forward, sum, Duplicated(x, dx))) ≈ 3

    dx = Metal.zeros(Float32, 3)
    autodiff(Reverse, sum, Active, Duplicated(x, dx))
    @test Array(dx) ≈ ones(Float32, 3)
end

@testset "matmul" begin
    a = rand(Float32, 3, 4)
    b = rand(Float32, 4, 2)
    A, B = MtlArray(a), MtlArray(b)

    dA, dB = Metal.zeros(Float32, 3, 4), Metal.zeros(Float32, 4, 2)
    autodiff(Reverse, (A, B) -> sum(A * B), Active, Duplicated(A, dA), Duplicated(B, dB))
    @test Array(dA) ≈ ones(Float32, 3, 2) * b'
    @test Array(dB) ≈ a' * ones(Float32, 3, 2)

    # with a transposed operand
    at = MtlArray(collect(a'))
    dAt, dB = Metal.zeros(Float32, 4, 3), Metal.zeros(Float32, 4, 2)
    autodiff(Reverse, (At, B) -> sum(At' * B), Active, Duplicated(at, dAt), Duplicated(B, dB))
    @test Array(dAt) ≈ (ones(Float32, 3, 2) * b')'
    @test Array(dB) ≈ a' * ones(Float32, 3, 2)

    # 5-argument `mul!`
    C = Metal.ones(Float32, 3, 2)
    dC = Metal.ones(Float32, 3, 2)
    dA, dB = Metal.zeros(Float32, 3, 4), Metal.zeros(Float32, 4, 2)
    autodiff(Reverse, (C, A, B) -> (mul!(C, A, B, 2f0, 3f0); nothing), Const,
             Duplicated(C, dC), Duplicated(A, dA), Duplicated(B, dB))
    @test Array(dA) ≈ 2 .* ones(Float32, 3, 2) * b'
    @test Array(dB) ≈ 2 .* a' * ones(Float32, 3, 2)
    @test Array(dC) ≈ fill(3f0, 3, 2)
end

KA.@kernel function ka_square!(y, @Const(x))
    i = KA.@index(Global)
    @inbounds y[i] = x[i] * x[i]
end

function ka_square_launch!(y, x)
    backend = KA.get_backend(y)
    ka_square!(backend)(y, x; ndrange=length(y))
    KA.synchronize(backend)
    return
end

@testset "KernelAbstractions" begin
    x = MtlArray(Float32[1, 2, 3, 4])

    y, dy = Metal.zeros(Float32, 4), Metal.zeros(Float32, 4)
    dx = Metal.ones(Float32, 4)
    autodiff(Forward, ka_square_launch!, Duplicated(y, dy), Duplicated(x, dx))
    @test Array(y) ≈ Float32[1, 4, 9, 16]
    @test Array(dy) ≈ Float32[2, 4, 6, 8]

    y, dy = Metal.zeros(Float32, 4), Metal.ones(Float32, 4)
    dx = Metal.zeros(Float32, 4)
    autodiff(Reverse, ka_square_launch!, Duplicated(y, dy), Duplicated(x, dx))
    @test Array(dx) ≈ Float32[2, 4, 6, 8]
end
