
MPS.encode!(commandBuffer::MPSCommandBuffer, graph::MPSGraph, feeds::MPSGraphTensorDataDictionary, resultsDictionary::MPSGraphTensorDataDictionary) = @inline MPS.encode!(commandBuffer, graph, feeds, resultsDictionary, nil, MPSGraphExecutionDescriptor())
function MPS.encode!(commandBuffer::MPSCommandBuffer, graph::MPSGraph, feeds::MPSGraphTensorDataDictionary, resultsDictionary::MPSGraphTensorDataDictionary, targetOperations, executionDescriptor::MPSGraphExecutionDescriptor)
    MPS.record_continuation(commandBuffer) do
        @objc [graph::id{MPSGraph} encodeToCommandBuffer:commandBuffer::id{MPSCommandBuffer}
                                                      feeds:feeds::id{MPSGraphTensorDataDictionary}
                                           targetOperations:targetOperations::id{Object}
                                          resultsDictionary:resultsDictionary::id{MPSGraphTensorDataDictionary}
                                        executionDescriptor:executionDescriptor::id{MPSGraphExecutionDescriptor}]::Nothing
    end
    return resultsDictionary
end

function MPS.encode!(commandBuffer::MPSCommandBuffer, graph::MPSGraph, feeds::MPSGraphTensorDataDictionary, targetTensors::NSArray, targetOperations=nil, executionDescriptor::MPSGraphExecutionDescriptor=MPSGraphExecutionDescriptor())
    return MPS.record_continuation(commandBuffer) do
        @objc [graph::id{MPSGraph} encodeToCommandBuffer:commandBuffer::id{MPSCommandBuffer}
                                                      feeds:feeds::id{MPSGraphTensorDataDictionary}
                                              targetTensors:targetTensors::id{NSArray}
                                           targetOperations:targetOperations::id{Object}
                                        executionDescriptor:executionDescriptor::id{MPSGraphExecutionDescriptor}]::MPSGraphTensorDataDictionary
    end
end

function run(graph::MPSGraph, feeds::MPSGraphTensorDataDictionary, targetTensors::NSArray, targetOperations=nil)
    return @objc [graph::id{MPSGraph} runWithFeeds:feeds::id{MPSGraphTensorDataDictionary}
                                             targetTensors:targetTensors::id{NSArray}
                                          targetOperations:targetOperations::id{Object}]::MPSGraphTensorDataDictionary
end

function run(graph::MPSGraph, commandQueue, feeds::MPSGraphTensorDataDictionary, targetTensors::NSArray)
    Metal.flush!(commandQueue)
    # this executes synchronously, without going through Metal.jl's submission hook
    Metal.synchronize_pending!()
    return @objc [graph::id{MPSGraph} runWithMTLCommandQueue:commandQueue::id{MTLCommandQueue}
                                                     feeds:feeds::id{MPSGraphTensorDataDictionary}
                                             targetTensors:targetTensors::id{NSArray}
                                          targetOperations:nil::id{Object}]::MPSGraphTensorDataDictionary
end

const MPSGraphTensorShapedTypeDictionary = NSDictionary#{MPSGraphTensor, MPSGraphTensorShapedType}

compile(graph::MPSGraph, dev::MTLDevice, feeds::MPSGraphTensorShapedTypeDictionary, targetTensors::NSArray, targetOperations=nil, compilationDescriptor=nil) = compile(graph, MPSGraphDevice(dev), feeds, targetTensors, targetOperations, compilationDescriptor)
function compile(graph::MPSGraph, dev::MPSGraphDevice, feeds::MPSGraphTensorShapedTypeDictionary, targetTensors::NSArray, targetOperations=nil, compilationDescriptor=nil)
    return @objc [graph::id{MPSGraph} compileWithDevice:dev::id{MPSGraphDevice}
                                      feeds:feeds::id{MPSGraphTensorShapedTypeDictionary}
                              targetTensors:targetTensors::id{NSArray}
                           targetOperations:targetOperations::id{Object}
                      compilationDescriptor:compilationDescriptor::id{Object}]::MPSGraphExecutable
end

function MPSGraphExecutableSerializationDescriptor()
    return @objc [MPSGraphExecutableSerializationDescriptor new]::MPSGraphExecutableSerializationDescriptor
end

serialize(graphExe::MPSGraphExecutable, url, descriptor=MPSGraphExecutableSerializationDescriptor()) = serialize(graphExe, NSFileURL(url), descriptor)
function serialize(graphExe::MPSGraphExecutable, url::NSURL, descriptor=MPSGraphExecutableSerializationDescriptor())
    @objc [graphExe::id{MPSGraphExecutable} serializeToMPSGraphPackageAtURL:url::id{NSURL}
                              descriptor:descriptor::id{MPSGraphExecutableSerializationDescriptor}]::Nothing
end

"""
    MPSGraphExecutable(path::AbstractString, [compilationDescriptor])
    MPSGraphExecutable(url::NSURL, [compilationDescriptor])

Load the executable that [`serialize`](@ref) wrote to an MPSGraph package.

`compilationDescriptor` overrides the settings the executable was compiled with. It defaults
to a new `MPSGraphCompilationDescriptor`.
"""
function MPSGraphExecutable(path::AbstractString, compilationDescriptor=MPSGraphCompilationDescriptor())
    ispath(path) || throw(ArgumentError("No MPSGraph package at $path"))
    return MPSGraphExecutable(NSFileURL(path), compilationDescriptor)
end
function MPSGraphExecutable(url::NSURL, compilationDescriptor=MPSGraphCompilationDescriptor())
    # the default is a descriptor with default settings instead of `nil`: an executable that
    # was loaded without a descriptor crashes in MPSGraph when it runs a matrix
    # multiplication (seen on macOS 27.3)
    exe = @objc [[MPSGraphExecutable alloc]::id{MPSGraphExecutable} initWithMPSGraphPackageAtURL:url::id{NSURL}
                                                  compilationDescriptor:compilationDescriptor::id{Object}]::id{MPSGraphExecutable}
    exe == nil && throw(ArgumentError("Could not load an MPSGraph package from $(url.path)"))
    return MPSGraphExecutable(exe)
end

"""
    run(executable::MPSGraphExecutable, commandQueue, inputs::NSArray, [results], [executionDescriptor])

Run `executable` on `commandQueue` and wait for it to finish.

`inputs` holds one `MPSGraphTensorData` for each of the executable's feed tensors, in their
order. `results` optionally holds the `MPSGraphTensorData` to write the target tensors to;
without it, MPSGraph allocates them. Returns the results as an `NSArray`.
"""
function run(executable::MPSGraphExecutable, commandQueue, inputs::NSArray, results=nil, executionDescriptor=nil)
    Metal.flush!(commandQueue)
    # this executes synchronously, without going through Metal.jl's submission hook
    Metal.synchronize_pending!()
    return @objc [executable::id{MPSGraphExecutable} runWithMTLCommandQueue:commandQueue::id{MTLCommandQueue}
                                                                inputsArray:inputs::id{NSArray}
                                                               resultsArray:results::id{Object}
                                                        executionDescriptor:executionDescriptor::id{Object}]::NSArray
end


## cached graphs

# An execution descriptor that compiles graphs at optimization level 0 instead of 1: level 1
# executes operations on eltypes <= 16 bytes on the neural engine instead of the GPU, which
# performs worse and hangs when the matrices are too big. `relaxed` also allows MPSGraph to
# round `Float32` operands to a 19-bit format (TF32's), for `Metal.matmul_precision =
# :relaxed`; MPSGraph has this option from macOS 26 on.
function exec_desc(relaxed::Bool)
    compDesc = MPSGraphCompilationDescriptor()
    compDesc.optimizationLevel = MPSGraphOptimizationLevel0
    if relaxed && Metal.macos_version() >= v"26"
        compDesc.reducedPrecisionFastMath =
            MPSGraphReducedPrecisionFastMathAllowConvertingOperandsFromFP32ToFP19
    end

    execDesc = MPSGraphExecutionDescriptor()
    execDesc.compilationDescriptor = compDesc
    return execDesc
end
default_exec_desc() = @memoize begin
    exec_desc(false)
end::MPSGraphExecutionDescriptor
relaxed_exec_desc() = @memoize begin
    exec_desc(true)
end::MPSGraphExecutionDescriptor

function MPS.encode!(commandBuffer::MPSCommandBuffer, executable::MPSGraphExecutable,
                     inputs::NSArray, results::NSArray, executionDescriptor=nil)
    MPS.record_continuation(commandBuffer) do
        @objc [executable::id{MPSGraphExecutable} encodeToCommandBuffer:commandBuffer::id{MPSCommandBuffer}
                                                             inputsArray:inputs::id{NSArray}
                                                            resultsArray:results::id{NSArray}
                                                     executionDescriptor:executionDescriptor::id{Object}]::id{NSArray}
    end
    return results
end

# Graphs are built once per configuration and device, and reused; doing so dominates the
# run time of small operations. They are encoded as graphs, which MPSGraph compiles and
# caches itself. Compiling them to an MPSGraphExecutable would save a few µs of host time
# per call, but encoding an executable keeps every output buffer it is given alive.

"""
    CachedGraph(graph, inputs, outputs; constants=[])

Cache `graph`, given the placeholders it reads (`inputs`) and the tensors it produces
(`outputs`), in the order in which [`run!`](@ref) binds arrays to them. `constants` pairs
further placeholders with arrays that are bound on every run; unlike graph constants,
which MPSGraph converts through Float64, they hold any value exactly.
"""
struct CachedGraph
    graph::MPSGraph
    # the inputs passed to `run!`, followed by the constants
    placeholders::Vector{MPSGraphTensor}
    outputs::Vector{MPSGraphTensor}
    constants::Vector{MtlArray}
    # concurrent encoding of one graph is not documented to be safe
    lock::ReentrantLock
    # when the graph was last looked up in `graph_cache`, protected by `graph_cache_lock`
    last_use::Base.RefValue{Int}
end

function CachedGraph(graph::MPSGraph, inputs::Vector{MPSGraphTensor},
                     outputs::Vector{MPSGraphTensor};
                     constants::Vector{<:Pair{MPSGraphTensor}}=Pair{MPSGraphTensor,MtlArray}[])
    return CachedGraph(graph, [inputs; first.(constants)], outputs, last.(constants),
                       ReentrantLock(), Ref(0))
end

"""
    build_graph(key)::CachedGraph

Build the graph that `key` describes. Each operation defines a key type, holding everything
that determines the graph's structure (shapes, element types, flags), and a method for it.
"""
function build_graph end

const graph_cache = Dict{Any, CachedGraph}()
const graph_cache_lock = ReentrantLock()
const graph_cache_uses = Ref(0)     # number of lookups, protected by `graph_cache_lock`

# Compiled graphs take about 1 MiB of memory each (0.9 MiB for small matrix products and FFTs
# on an M1), so only keep the most recently used ones: programs that work with arrays of many
# sizes would otherwise use more and more memory.
const GRAPH_CACHE_SIZE = 256
const graph_cache_removals = Ref(0) # protected by `graph_cache_lock`

function cached_graph(key)
    collect_garbage = false
    graph = @lock graph_cache_lock begin
        graph = get!(graph_cache, (device(), key)) do
            # the graph can outlive the caller's allocation cache, which would reuse the memory
            # of its constants
            @uncached build_graph(key)
        end
        graph.last_use[] = (graph_cache_uses[] += 1)
        if length(graph_cache) > GRAPH_CACHE_SIZE
            oldest = argmin(entry -> last(entry).last_use[], graph_cache)
            delete!(graph_cache, first(oldest))
            graph_cache_removals[] += 1
            collect_garbage = graph_cache_removals[] % GRAPH_CACHE_SIZE == 0
        end
        graph
    end
    # other tasks may still be using the graphs that were removed, so the garbage collector has
    # to release them. it doesn't know how much memory they take, so may not run for a while.
    # (building this many graphs takes much longer than collecting garbage)
    collect_garbage && GC.gc(true)
    return graph
end

"""
    run!(graph::CachedGraph, outputs, inputs; relaxed=false)

Encode `graph` on the current task's queue, reading the arrays in `inputs` and writing those
in `outputs`, and commit it without waiting for completion. `relaxed` lets MPSGraph reduce
the precision of `Float32` operands (see `exec_desc`); graphs that are run both ways
should be cached under different keys.
"""
function run!(cached::CachedGraph, outputs::Tuple, inputs::Tuple; relaxed::Bool=false)
    ninputs = length(cached.placeholders) - length(cached.constants)
    noutputs = length(cached.outputs)
    length(inputs) == ninputs && length(outputs) == noutputs ||
        throw(ArgumentError("graph takes $ninputs inputs and $noutputs outputs"))
    # MPS aborts the process on empty buffers; operations must handle empty arrays
    (any(isempty, inputs) || any(isempty, outputs)) &&
        throw(ArgumentError("cannot run a graph on empty arrays"))
    feeds = Dict{MPSGraphTensor,MPSGraphTensorData}(
        zip(cached.placeholders, map(MPSGraphTensorData, (inputs..., cached.constants...))))
    results = Dict{MPSGraphTensor,MPSGraphTensorData}(
        zip(cached.outputs, map(MPSGraphTensorData, outputs)))

    cmdbuf = MPSCommandBuffer(Metal.global_queue(device()))
    @lock cached.lock begin
        encode!(cmdbuf, cached.graph, NSDictionary(feeds), NSDictionary(results), nil,
                relaxed ? relaxed_exec_desc() : default_exec_desc())
    end
    commit!(cmdbuf)
    return
end
