# The wrappers of MPSGraph's operations (lib/mpsgraphs/operations.jl), each run in a graph of
# its own and checked against Julia. MPSGraph's dimensions are those of Julia reversed, see
# `placeholderTensor` and `mps_axis`.

using .MPSGraphs: MPSGraph, MPSGraphTensor, placeholderTensor, CachedGraph, run!, mps_axis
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
