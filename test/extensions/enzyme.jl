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

@testset "copies" begin
    cp!(y, x) = (copyto!(y, x); nothing)

    # between `MtlArray`s
    x = MtlArray(Float32[1, 2, 3, 4])
    y, dy = Metal.zeros(Float32, 4), Metal.ones(Float32, 4)
    dx = Metal.zeros(Float32, 4)
    autodiff(Reverse, cp!, Const, Duplicated(y, dy), Duplicated(x, dx))
    @test Array(y) == Array(x)
    @test Array(dx) == ones(Float32, 4)
    @test Array(dy) == zeros(Float32, 4)

    y = Metal.zeros(Float32, 4)
    dx = MtlArray(Float32[1, 2, 3, 4])
    autodiff(Forward, cp!, Const, Duplicated(y, dy), Duplicated(x, dx))
    @test Array(y) == Array(x)
    @test Array(dy) == Float32[1, 2, 3, 4]
    autodiff(Forward, cp!, Const, Duplicated(y, dy), Const(x))
    @test Array(dy) == zeros(Float32, 4)

    # between an `MtlArray` and an `Array`
    h, dh = Float32[1, 2, 3, 4], zeros(Float32, 4)
    dy = Metal.ones(Float32, 4)
    autodiff(Reverse, cp!, Const, Duplicated(y, dy), Duplicated(h, dh))
    @test dh == ones(Float32, 4)
    @test Array(dy) == zeros(Float32, 4)

    dx = Metal.zeros(Float32, 4)
    autodiff(Reverse, x -> sum(Array(x)), Active, Duplicated(x, dx))
    @test Array(dx) == ones(Float32, 4)

    # with runtime activity, a shadow that is its primal isn't written to
    y = zeros(Float32, 4)
    autodiff(set_runtime_activity(Reverse), cp!, Const, Duplicated(y, y), Const(x))
    @test y == Array(x)
    y, dy = Metal.zeros(Float32, 4), Metal.ones(Float32, 4)
    autodiff(set_runtime_activity(Forward), cp!, Const, Duplicated(y, dy), Duplicated(x, x))
    @test Array(dy) == zeros(Float32, 4)

    # a constant destination has no shadow to return
    y = zeros(Float32, 4)
    @test_throws ArgumentError autodiff(ForwardWithPrimal, (y, x) -> sum(copyto!(y, x)),
                                        Duplicated, Const(y), Duplicated(x, dx))
    @test autodiff(set_runtime_activity(ForwardWithPrimal), (y, x) -> sum(copyto!(y, x)),
                   Duplicated, Const(y), Duplicated(x, dx)) == (0, 10)

    # with offsets, within one array: the cotangents of the overwritten elements move to
    # the elements they were copied from
    shift!(x) = (copyto!(x, 2, x, 1, 3); nothing)
    # (only a small copy between shared arrays, done on the CPU, supports overlapping ranges)
    x = MtlArray{Float32,1,Metal.SharedStorage}(Float32[1, 2, 3, 4])
    dx = MtlArray{Float32,1,Metal.SharedStorage}(Float32[1, 10, 100, 1000])
    autodiff(Reverse, shift!, Const, Duplicated(x, dx))
    @test Array(x) == Float32[1, 1, 2, 3]
    @test Array(dx) == Float32[11, 100, 1000, 0]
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

function square!(y, x)
    i = thread_position_in_grid().x
    if i <= length(y)
        @inbounds y[i] = x[i] * x[i]
    end
    return
end

function scale!(y, a, x, s)
    i = thread_position_in_grid().x
    @inbounds y[i] = s * a[i] * x[i] * x[i]
    return
end

function square_y!(y, x)
    i = thread_position_in_grid().y
    @inbounds y[i] = x[i] * x[i]
    return
end

function square_2d!(y, x)
    p = thread_position_in_grid()
    @inbounds y[p.x, p.y] = x[p.x, p.y] * x[p.x, p.y]
    return
end

function square_stride!(y, x)
    i = thread_position_in_grid().x
    while i <= length(y)
        @inbounds y[i] = x[i] * x[i]
        i += threads_per_grid().x
    end
    return
end

function square_rand!(y, x)
    i = thread_position_in_grid().x
    @inbounds y[i] = x[i] * x[i] + 0 * rand(Float32)
    return
end

function square_log!(y, x)
    i = thread_position_in_grid().x
    i == 1 && @mtlprintf("logging\n")
    @inbounds y[i] = x[i] * x[i]
    return
end

# whether differentiating `f(y, x)` gives the gradient of `y = x .^ 2`, or fails with an
# error of the given type
function differentiates(f, mode, xa; fails_with::Type=Union{})
    x = MtlArray(xa)
    y, dy, dx = seeded(mode, x)
    try
        autodiff(mode, f, Const, Duplicated(y, dy), Duplicated(x, dx))
    catch err
        err isa fails_with || rethrow()
        return false
    end
    return gradient(mode, dy, dx) ≈ 2 .* xa
end

# zero-initialized primal and seeded shadow arrays for `y = f(x)`, in forward or reverse mode
function seeded(mode, x)
    y = Metal.zeros(eltype(x), size(x))
    if mode === Forward
        dx, dy = Metal.ones(eltype(x), size(x)), Metal.zeros(eltype(x), size(x))
    else
        dx, dy = Metal.zeros(eltype(x), size(x)), Metal.ones(eltype(x), size(x))
    end
    return y, dy, dx
end
# the derivative seen by the shadow that wasn't seeded
gradient(mode, dy, dx) = Array(mode === Forward ? dy : dx)

@testset "emulated Float64" begin
    launch(y, x) = (@metal threads=4 square!(y, x); nothing)
    xa = [1.0, 2.0, 3.0, 0.1]
    @test differentiates(launch, Forward, xa)
    # accumulating the gradient needs atomic additions
    @test_broken differentiates(launch, Reverse, xa; fails_with=Metal.GPUCompiler.InvalidIRError)
end

@testset "kernel launches" begin
    xa = Float32[1, 2, 3, 4]

    @testset "$mode" for mode in (Forward, Reverse)
        x = MtlArray(xa)

        y, dy, dx = seeded(mode, x)
        autodiff(mode, (y, x) -> (@metal threads=4 square!(y, x); nothing), Const,
                 Duplicated(y, dy), Duplicated(x, dx))
        @test Array(y) ≈ xa .^ 2
        @test gradient(mode, dy, dx) ≈ 2 .* xa

        # with a constant array and a constant scalar
        a = MtlArray(Float32[1, 2, 3, 4])
        y, dy, dx = seeded(mode, x)
        autodiff(mode, (y, a, x, s) -> (@metal threads=4 scale!(y, a, x, s); nothing), Const,
                 Duplicated(y, dy), Const(a), Duplicated(x, dx), Const(3f0))
        @test gradient(mode, dy, dx) ≈ 6 .* Array(a) .* xa

        # compiled first, then launched by calling the kernel object
        y, dy, dx = seeded(mode, x)
        function launch_later(y, x)
            kernel = @metal launch=false square!(y, x)
            kernel(y, x; threads=min(length(y), kernel.maxthreads))
            return
        end
        autodiff(mode, launch_later, Const, Duplicated(y, dy), Duplicated(x, dx))
        @test gradient(mode, dy, dx) ≈ 2 .* xa
        y, dy, dx = seeded(mode, x)
        function launch_compiled(y, x)
            tt = Tuple{typeof(Metal.mtlconvert(y)), typeof(Metal.mtlconvert(x))}
            kernel = Metal.mtlfunction(square!, tt)
            kernel(y, x; threads=length(y))
            return
        end
        autodiff(mode, launch_compiled, Const, Duplicated(y, dy), Duplicated(x, dx))
        @test gradient(mode, dy, dx) ≈ 2 .* xa

        # launch and compiler keywords; the tape has an entry per thread of the grid
        xb = MtlArray(Float32.(1:24))
        y, dy, dx = seeded(mode, xb)
        autodiff(mode, (y, x) -> (@metal groups=3 threads=8 maxthreads=8 name="sq" square!(y, x); nothing),
                 Const, Duplicated(y, dy), Duplicated(xb, dx))
        @test gradient(mode, dy, dx) ≈ 2 .* Array(xb)
        y, dy, dx = seeded(mode, x)
        autodiff(mode, (y, x) -> (@metal threads=(1, 4) square_y!(y, x); nothing), Const,
                 Duplicated(y, dy), Duplicated(x, dx))
        @test gradient(mode, dy, dx) ≈ 2 .* xa

        # array wrappers
        xm = MtlArray(reshape(Float32.(1:8), 2, 4))
        y, dy, dx = seeded(mode, xm)
        autodiff(mode, (y, x) -> (@metal threads=8 square!(vec(y), reshape(x, 8)); nothing),
                 Const, Duplicated(y, dy), Duplicated(xm, dx))
        @test gradient(mode, dy, dx) ≈ 2 .* Array(xm)
        xv = MtlArray(Float32.(1:8))
        _, _, dxv = seeded(mode, xv)
        y, dy, _ = seeded(mode, x)
        autodiff(mode, (y, x) -> (@metal threads=4 square!(y, view(x, 3:6)); nothing), Const,
                 Duplicated(y, dy), Duplicated(xv, dxv))
        @test (mode === Forward ? Array(dy) : Array(dxv)[3:6]) ≈ 2 .* Float32[3, 4, 5, 6]

        # a two-dimensional grid, indexing with several components of the thread position
        xm = MtlArray(reshape(Float32.(1:24), 4, 6))
        y, dy, dx = seeded(mode, xm)
        autodiff(mode, (y, x) -> (@metal threads=(2, 2) groups=(2, 3) square_2d!(y, x); nothing),
                 Const, Duplicated(y, dy), Duplicated(xm, dx))
        @test Array(y) ≈ Array(xm) .^ 2
        @test gradient(mode, dy, dx) ≈ 2 .* Array(xm)
    end

    @testset "batched forward" begin
        x = MtlArray(xa)
        y = Metal.zeros(Float32, 4)
        dx = (Metal.ones(Float32, 4), MtlArray(fill(2f0, 4)))
        dy = (Metal.zeros(Float32, 4), Metal.zeros(Float32, 4))
        autodiff(Forward, (y, x) -> (@metal threads=4 square!(y, x); nothing), Const,
                 BatchDuplicated(y, dy), BatchDuplicated(x, dx))
        @test Array(dy[1]) ≈ 2 .* xa
        @test Array(dy[2]) ≈ 4 .* xa
    end

    # the derivative with respect to a scalar would have to be summed over all threads
    @testset "active scalar" begin
        x, a = MtlArray(xa), Metal.ones(Float32, 4)
        y, dy, dx = seeded(Reverse, x)
        @test_throws ArgumentError autodiff(Reverse,
            (y, a, x, s) -> (@metal threads=4 scale!(y, a, x, s); nothing), Const,
            Duplicated(y, dy), Const(a), Duplicated(x, dx), Active(3f0))

        # Enzyme passes scalars to a rule on a kernel object as active, even constant ones
        function launch_later(y, a, x, s)
            kernel = @metal launch=false scale!(y, a, x, s)
            kernel(y, a, x, s; threads=length(y))
            return
        end
        @test_throws ArgumentError autodiff(Reverse, launch_later, Const,
            Duplicated(y, dy), Const(a), Duplicated(x, dx), Const(3f0))
    end

    @testset "captured arrays" begin
        function launch_closure(y, x, a)
            @metal threads=4 ((y, x) -> (i = thread_position_in_grid().x;
                                         @inbounds y[i] = a[i] * x[i] * x[i];
                                         nothing))(y, x)
            return
        end
        x, a = MtlArray(xa), MtlArray(Float32[1, 2, 3, 4])
        @testset "$mode" for mode in (Forward, Reverse)
            y, dy, dx = seeded(mode, x)
            autodiff(mode, launch_closure, Const, Duplicated(y, dy), Duplicated(x, dx), Const(a))
            @test gradient(mode, dy, dx) ≈ 2 .* Array(a) .* xa

            # the kernel function is constant, so its captures can't be differentiated
            y, dy, dx = seeded(mode, x)
            @test_throws ArgumentError autodiff(mode, launch_closure, Const, Duplicated(y, dy),
                                                Duplicated(x, dx),
                                                Duplicated(a, Metal.zeros(Float32, 4)))
        end
    end

    @testset "unsupported" begin
        # loops whose trip count isn't known need a tape that is allocated on the device
        @test differentiates((y, x) -> (@metal threads=2 square_stride!(y, x); nothing), Forward, xa)
        @test_broken differentiates((y, x) -> (@metal threads=2 square_stride!(y, x); nothing),
                                    Reverse, xa; fails_with=Metal.GPUCompiler.InvalidIRError)

        # code that can throw a Julia exception, such as the device RNG, isn't compiled for
        # the GPU when Enzyme differentiates it
        @test_broken differentiates((y, x) -> (@metal threads=4 square_rand!(y, x); nothing),
                                    Forward, xa; fails_with=Metal.GPUCompiler.InvalidIRError)
        # neither are calls to variadic functions
        @test_broken differentiates((y, x) -> (@metal threads=4 square_log!(y, x); nothing),
                                    Forward, xa; fails_with=Metal.LLVM.LLVMException)
    end
end
