# The wrappers of MPSGraph's operations (lib/mpsgraphs/operations.jl), each run in a graph of
# its own and checked against Julia. MPSGraph's dimensions are those of Julia reversed, see
# `placeholderTensor` and `mps_axis`.

using .MPSGraphs: MPSGraph, MPSGraphTensor, placeholderTensor, CachedGraph, run!, mps_axis
using .MPS: MPSShape
using ObjectiveC.Foundation: NSArray

# Run the graph that `f(graph, placeholders...)` builds on `inputs`, one placeholder per
# input, and return the tensors it returns, in arrays of `outputs`' element types and sizes.
function run_op(f, outputs::Tuple, inputs::MtlArray...)
    graph = MPSGraph()
    placeholders = MPSGraphTensor[placeholderTensor(graph, size(x), eltype(x)) for x in inputs]
    results = f(graph, placeholders...)
    results isa Tuple || (results = (results,))
    outs = map(((T, dims),) -> MtlArray{T}(undef, dims), outputs)
    run!(CachedGraph(graph, placeholders, collect(MPSGraphTensor, results)), outs, inputs)
    return length(outs) == 1 ? Array(only(outs)) : map(Array, outs)
end
run_op(f, T::Type, dims::Dims, inputs::MtlArray...) = run_op(f, ((T, dims),), inputs...)

@testset "sliceTensor" begin
    a = rand(Float32, 6, 5, 3)
    @testset "dims=$dim" for (dim, start, len) in ((1, 1, 4), (2, 1, 3), (3, 2, 1))
        inds = ntuple(d -> d == dim ? (start + 1:start + len) : (1:size(a, d)), 3)
        r = run_op(Float32, map(length, inds), MtlArray(a)) do graph, x
            MPSGraphs.sliceTensor(graph, x, mps_axis(3, dim), start, len)
        end
        @test r == a[inds...]
    end
end

@testset "concatTensors" begin
    a = rand(Float32, 6, 5); b = rand(Float32, 6, 3); c = rand(Float32, 2, 5)
    r = run_op(Float32, (6, 8), MtlArray(a), MtlArray(b)) do graph, x, y
        MPSGraphs.concatTensors(graph, NSArray([x, y]), mps_axis(2, 2))
    end
    @test r == hcat(a, b)
    r = run_op(Float32, (8, 5), MtlArray(a), MtlArray(c)) do graph, x, y
        MPSGraphs.concatTensors(graph, NSArray([x, y]), mps_axis(2, 1))
    end
    @test r == vcat(a, c)
    # more than two tensors
    r = run_op(Float32, (6, 13), MtlArray(a), MtlArray(b), MtlArray(a)) do graph, x, y, z
        MPSGraphs.concatTensors(graph, NSArray([x, y, z]), mps_axis(2, 2))
    end
    @test r == hcat(a, b, a)
end

@testset "mps_axis" begin
    @test mps_axis(3, 1) == 2
    @test mps_axis(3, 3) == 0
    @test mps_axis((4, 5), 1) == 1
    @test_throws ArgumentError mps_axis(3, 0)
    @test_throws ArgumentError mps_axis(3, 4)
end

@testset "shapeOfTensor" begin
    r = run_op(Int32, (3,), MtlArray(rand(Float32, 4, 5, 6))) do graph, x
        MPSGraphs.shapeOfTensor(graph, x)
    end
    @test r == Int32[6, 5, 4]
end

@testset "broadcastTensor" begin
    a = rand(Float32, 3, 1)
    r = run_op(Float32, (3, 4), MtlArray(a)) do graph, x
        MPSGraphs.broadcastTensor(graph, x, convert(MPSShape, [4, 3]))
    end
    @test r == repeat(a, 1, 4)
    # to the shape of another tensor
    r = run_op(Float32, (3, 4), MtlArray(a), MtlArray(zeros(Float32, 3, 4))) do graph, x, y
        MPSGraphs.broadcastTensor(graph, x, MPSGraphs.shapeOfTensor(graph, y))
    end
    @test r == repeat(a, 1, 4)
end

@testset "castTensor $S => $T" for (S, T) in ((Float32, Float16), (Int32, Float32), (Float32, Int32))
    a = S <: Integer ? rand(S(-100):S(100), 4, 3) : S.(rand(-100:100, 4, 3)) ./ S(4)
    r = run_op(T, size(a), MtlArray(a)) do graph, x
        MPSGraphs.castTensor(graph, x, T)
    end
    @test r == (T <: Integer ? unsafe_trunc.(T, a) : T.(a))
end

@testset "reshapeTensor" begin
    a = rand(Float32, 6, 4)
    r = run_op(Float32, (4, 3, 2), MtlArray(a)) do graph, x
        MPSGraphs.reshapeTensor(graph, x, convert(MPSShape, [2, 3, 4]))
    end
    @test r == reshape(a, 4, 3, 2)
end

@testset "constants" begin
    a = rand(Float32, 4, 3)
    r = run_op(Float32, size(a), MtlArray(a)) do graph, x
        MPSGraphs.additionWithPrimaryTensor(graph, x,
                                            MPSGraphs.constantWithScalar(graph, 2.5, Float32))
    end
    @test r ≈ a .+ 2.5f0
    c = rand(ComplexF32, 4, 3)
    r = run_op(ComplexF32, size(c), MtlArray(c)) do graph, x
        MPSGraphs.multiplicationWithPrimaryTensor(graph, x,
                                                  MPSGraphs.complexConstant(graph, 2 + 3im, ComplexF32))
    end
    @test r ≈ c .* (2 + 3im)
end

@testset "matrixMultiplicationWithPrimaryTensor" begin
    a = rand(Float32, 5, 7); b = rand(Float32, 7, 3)
    # (in MPSGraph's reversed layout, the matrices are transposed: Bᵀ·Aᵀ = (A·B)ᵀ)
    r = run_op(Float32, (5, 3), MtlArray(a), MtlArray(b)) do graph, x, y
        MPSGraphs.matrixMultiplicationWithPrimaryTensor(graph, y, x)
    end
    @test r ≈ a * b
end

@testset "elementwise $T" for T in (Float32, Int32)
    a = T <: Integer ? rand(T(-10):T(10), 4, 3) : rand(T, 4, 3)
    b = T <: Integer ? rand(T(-10):T(10), 4, 3) : rand(T, 4, 3)
    A, B = MtlArray(a), MtlArray(b)
    binary(op) = run_op((graph, x, y) -> op(graph, x, y), T, size(a), A, B)
    @test binary(MPSGraphs.additionWithPrimaryTensor) == a .+ b
    @test binary(MPSGraphs.multiplicationWithPrimaryTensor) == a .* b
    @test binary(MPSGraphs.maximumWithPrimaryTensor) == max.(a, b)
    @test binary(MPSGraphs.minimumWithPrimaryTensor) == min.(a, b)
    @test run_op((graph, x) -> MPSGraphs.negativeWithTensor(graph, x), T, size(a), A) == -a
    @test run_op((graph, x) -> MPSGraphs.identityWithTensor(graph, x), T, size(a), A) == a
    @testset "binary_operation $op" for (op, f) in ((:sum, +), (:product, *),
                                                     (:maximum, max), (:minimum, min))
        r = run_op(T, size(a), A, B) do graph, x, y
            MPSGraphs.binary_operation(graph, op, T, x, y)
        end
        @test r == f.(a, b)
    end
end

@testset "NaN propagation" begin
    a = Float32[1, NaN, 3, NaN]; b = Float32[2, 2, NaN, NaN]
    for (f, op) in ((max, MPSGraphs.maximumWithNaNPropagationWithPrimaryTensor),
                    (min, MPSGraphs.minimumWithNaNPropagationWithPrimaryTensor))
        r = run_op((graph, x, y) -> op(graph, x, y), Float32, (4,), MtlArray(a), MtlArray(b))
        @test isequal(r, f.(a, b))
    end
    # (which is what `binary_operation` uses for floats, like Base)
    r = run_op(Float32, (4,), MtlArray(a), MtlArray(b)) do graph, x, y
        MPSGraphs.binary_operation(graph, :maximum, Float32, x, y)
    end
    @test isequal(r, max.(a, b))
    @test_throws ArgumentError run_op(Float32, (4,), MtlArray(a), MtlArray(b)) do graph, x, y
        MPSGraphs.binary_operation(graph, :mean, Float32, x, y)
    end
end

@testset "transposeTensor" begin
    a = rand(Float32, 4, 3, 2)
    r = run_op(Float32, (3, 4, 2), MtlArray(a)) do graph, x
        MPSGraphs.transposeTensor(graph, x, mps_axis(3, 1), mps_axis(3, 2))
    end
    @test r == permutedims(a, (2, 1, 3))
end

@testset "complex" begin
    c = rand(ComplexF32, 4, 3)
    C = MtlArray(c)
    @test run_op((graph, x) -> MPSGraphs.conjugateWithTensor(graph, x), ComplexF32, size(c), C) == conj(c)
    @test run_op((graph, x) -> MPSGraphs.realPartOfTensor(graph, x), Float32, size(c), C) == real(c)
    @test run_op((graph, x) -> MPSGraphs.imaginaryPartOfTensor(graph, x), Float32, size(c), C) == imag(c)
    r = run_op(ComplexF32, size(c), MtlArray(real(c)), MtlArray(imag(c))) do graph, x, y
        MPSGraphs.complexTensorWithRealTensor(graph, x, y)
    end
    @test r == c
end

# (scaledDotProductAttentionWithQueryTensor is tested in sdpa.jl)
