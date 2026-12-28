using GPUArrays
using .MPS: MPSShape
using .MPSGraphs: MPSGraph, MPSGraphDevice, MPSGraphShapedType, MPSGraphExecutable,
                  MPSGraphExecutableSerializationDescriptor, MPSGraphTensor, MPSGraphTensorData,
                  placeholderTensor, matrixMultiplicationWithPrimaryTensor

graph = MPSGraph()
@test graph isa MPSGraph

dev = device()
graphdev = MPSGraphDevice(dev)
@test graphdev isa MPSGraphDevice
@test graphdev.type == MPSGraphs.MPSGraphDeviceTypeMetal
@test graphdev.metalDevice == dev

mpsh = convert(MPS.MPSShape, (2,3,4))
shtyp = MPSGraphShapedType(mpsh, Float32)
@test shtyp.shape == convert(MPS.MPSShape,(2,3,4))
@test shtyp.dataType == MPS.MPSDataTypeFloat32

@testset "cached graphs release their arrays" begin
    # MPSGraphExecutable keeps every output buffer it is encoded with alive
    A = MtlArray(rand(Float32, 1024, 1024))
    # the device's allocated size does not reliably drop when buffers are freed, but can
    # stay at the peak of what was alive at once. outputs are only released when the GC
    # finalizes them (and the objects MPS wraps them in), so collect after every few runs
    # to bound that peak; otherwise a late GC during the measured runs looks like a leak.
    # with the Metal 4 command API, collected buffers are only released on the next
    # allocation or device synchronization.
    allocated() = (GC.gc(true); device_synchronize(); Int(dev.currentAllocatedSize))
    batches(n) = foreach(1:n) do _
        foreach(_ -> MPSGraphs.accumulate!(+, similar(A), A; dims=2), 1:10)
        allocated()
    end
    # also lets MPSGraph grow its internal pools
    batches(10)
    before = allocated()
    batches(10)
    @test allocated() - before < 25 * sizeof(A)
end

struct TestGraphKey
    id::Int
end
MPSGraphs.build_graph(::TestGraphKey) =
    MPSGraphs.CachedGraph(MPSGraph(), MPSGraphTensor[], MPSGraphTensor[])

@testset "number of cached graphs" begin
    # only the graphs that were used most recently are kept
    limit = MPSGraphs.GRAPH_CACHE_SIZE
    lookup(id) = MPSGraphs.cached_graph(TestGraphKey(id))
    unused, used = lookup(1), lookup(2)
    for id in 3:2limit
        lookup(id)
        lookup(2) === used || error("a graph that is in use was removed")
    end
    @test length(MPSGraphs.graph_cache) == limit
    @test lookup(2) === used
    @test lookup(1) !== unused
end

@testset "constants of cached graphs in an allocation cache" begin
    A = MtlArray(Float32[1 2; 3 4])
    # (values that other tests don't use, so that the graphs are built here)
    scan() = Array(MPSGraphs.accumulate!(+, similar(A), A; dims=2, init=0.125f0))
    reduction() = Array(MPSGraphs.reduce!(+, similar(A, 2, 1), A; init=0.125f0))
    cache = GPUArrays.AllocCache()
    GPUArrays.@cached cache begin
        scan()
        reduction()
    end
    # the cache hands out its memory again, which the graphs shouldn't be using
    GPUArrays.@cached cache for _ in 1:8
        fill!(MtlArray{Float32}(undef, 1), 1000f0)
    end
    @test scan() == [1.125 3.125; 3.125 7.125]
    @test reduction() == [3.125; 7.125;;]
end

@testset "command buffers committed while encoding" begin
    # MPSGraph commits the command buffer it encodes into and continues with a new one by
    # itself when encoding large graphs (on an M1 with macOS 27, for the products we tried
    # with 2^25 output elements or more). that command buffer needs to be recorded for its
    # errors to be reported.
    A = MtlArray(rand(Float32, 4096, 1))
    B = MtlArray(rand(Float32, 1, 8192))
    C = MtlArray{Float32}(undef, 4096, 8192)
    # (with private storage, A and B are uploaded on the default queue, which isn't ordered
    # with the one used below)
    synchronize()
    graph = MPSGraph()
    a = placeholderTensor(graph, size(A), Float32)
    b = placeholderTensor(graph, size(B), Float32)
    c = matrixMultiplicationWithPrimaryTensor(graph, b, a)
    feeds = Dict{MPSGraphTensor,MPSGraphTensorData}(a => MPSGraphTensorData(A),
                                                    b => MPSGraphTensorData(B))
    results = Dict{MPSGraphTensor,MPSGraphTensorData}(c => MPSGraphTensorData(C))

    queue = MTL.MTLCommandQueue(dev)
    cmdbuf = MPS.MPSCommandBuffer(queue)
    submitted = cmdbuf.commandBuffer
    MPS.encode!(cmdbuf, graph, NSDictionary(feeds), NSDictionary(results), nil,
                MPSGraphs.default_exec_desc())
    if cmdbuf.commandBuffer != submitted
        @test MTL.last_committed(queue) == submitted
        @test MTL.pending_submission_count(queue) == 1
    else
        @test_skip MTL.last_committed(queue) == submitted
    end
    MTL.commit!(cmdbuf)
    synchronize(queue)
    @test Array(C[1:4, 1:4]) ≈ Array(A)[1:4, :] * Array(B)[:, 1:4]
end

@testset "executable serialization descriptor" begin
    desc = MPSGraphExecutableSerializationDescriptor()
    @test desc isa MPSGraphExecutableSerializationDescriptor
    @test !desc.append
    @test desc.deploymentPlatform == MPSGraphs.MPSGraphDeploymentPlatformMacOS
    # not set on a descriptor that was allocated, but never initialized
    @test desc.minimumDeploymentTarget isa NSString

    desc.append = true
    @test desc.append
    desc.deploymentPlatform = MPSGraphs.MPSGraphDeploymentPlatformIOS
    @test desc.deploymentPlatform == MPSGraphs.MPSGraphDeploymentPlatformIOS
    desc.minimumDeploymentTarget = NSString("17.0")
    @test string(desc.minimumDeploymentTarget) == "17.0"
end

@testset "executable serialization" begin
    graph = MPSGraph()
    a = placeholderTensor(graph, (4, 4), Float32)
    c = matrixMultiplicationWithPrimaryTensor(graph, a, a)
    feeds = NSDictionary(Dict(a => MPSGraphShapedType((4, 4), Float32)))
    exe = MPSGraphs.compile(graph, dev, feeds, NSArray([c]))
    @test exe isa MPSGraphExecutable

    # asymmetric, so that a transposed product does not match
    input = Float32[(i + 2j) / 16 for i in 1:4, j in 1:4]
    function run_executable(executable)
        A = MtlArray(input)
        C = Metal.zeros(Float32, 4, 4)
        results = MPSGraphs.run(executable, Metal.global_queue(dev),
                                NSArray([MPSGraphTensorData(A)]), NSArray([MPSGraphTensorData(C)]))
        @test length(results) == 1
        return Array(C)
    end
    @test run_executable(exe) ≈ input * input

    # for loading with an explicit compilation descriptor
    compdesc = MPSGraphs.MPSGraphCompilationDescriptor()
    compdesc.optimizationLevel = MPSGraphs.MPSGraphOptimizationLevel0

    mktempdir() do dir
        @testset "$name" for (name, target) in (("path", identity), ("URL", NSFileURL))
            path = joinpath(dir, "default-$name.mpsgraphpackage")
            MPSGraphs.serialize(exe, target(path))
            @test isdir(path) && !isempty(readdir(path))
            # a package written without its original module aborts the process here
            loaded = MPSGraphExecutable(target(path))
            @test loaded isa MPSGraphExecutable
            @test run_executable(loaded) ≈ input * input

            path = joinpath(dir, "descriptor-$name.mpsgraphpackage")
            MPSGraphs.serialize(exe, target(path), MPSGraphExecutableSerializationDescriptor())
            @test isdir(path) && !isempty(readdir(path))
            loaded = MPSGraphExecutable(target(path), compdesc)
            @test run_executable(loaded) ≈ input * input
        end

        @test_throws ArgumentError MPSGraphExecutable(joinpath(dir, "missing.mpsgraphpackage"))
    end
end
