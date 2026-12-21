# memory operations
# TODO: Properly use dispatch capabilities for these functions


## managed buffers

# GPU operations execute asynchronously, so before accessing memory from the CPU we need to
# wait for the GPU operations that use it. instead of synchronizing the entire device, we
# keep track of the queue that last used a buffer, and whether it may still be using it.
#
# ownership is only changed while holding the `submission_lock`, and before encoding the
# operation that uses the buffer, so that other tasks can safely wait for that operation.

mutable struct Managed
    const buffer::MTLBuffer

    # the CPU address of the buffer's contents, or C_NULL for private buffers
    const host_ptr::Ptr{Cvoid}

    # the queue that last used the buffer
    queue::Union{Nothing,ConcreteBatchedQueue}

    # whether operations on `queue` may still be using the buffer
    Base.@atomic dirty::Bool

    # incremented on every use, to detect uses that happen while synchronizing
    epoch::Int

    function Managed(buffer::MTLBuffer)
        host_ptr = buffer.storageMode == MTL.MTLStorageModePrivate ? C_NULL :
                   convert(Ptr{Cvoid}, buffer)
        new(buffer, host_ptr, nothing, false, 0)
    end
end

Base.sizeof(managed::Managed) = sizeof(managed.buffer)

# the buffer may have been released already (the array was freed), so print its handle
# without sending it any message
Base.show(io::IO, managed::Managed) =
    print(io, typeof(managed), "(buffer=", repr(UInt(pointer(managed.buffer))), ")")

# whether `bq` can use the buffer without first waiting for another queue
function can_take_ownership(managed::Managed, bq::BatchedCommandQueue)
    managed.queue === bq || managed.queue === nothing || !(Base.@atomic managed.dirty)
end

# record that `bq` is about to use the buffer. the caller must hold the `submission_lock`
# until the operation has been encoded, and must have checked `can_take_ownership` first.
function take_ownership!(managed::Managed, bq::BatchedCommandQueue)
    managed.queue = bq
    managed.epoch += 1
    Base.@atomic :release managed.dirty = true
    return managed
end

# wait for the GPU to finish using the buffer, e.g., before accessing it from the CPU
@inline function maybe_synchronize(managed::Managed)
    (Base.@atomic :acquire managed.dirty) && synchronize(managed)
    return
end
@noinline function synchronize(managed::Managed)
    while true
        # look up the work to wait for
        queue, epoch = Base.@lock submission_lock begin
            (Base.@atomic managed.dirty) ? (managed.queue, managed.epoch) : (nothing, nothing)
        end
        epoch === nothing && return

        # wait for it, without holding any locks
        queue === nothing || synchronize_queue(queue)

        # the buffer may have been used again while we were waiting
        done = Base.@lock submission_lock begin
            managed.epoch == epoch && (Base.@atomic managed.dirty = false; true)
        end
        done && return
    end
end


## pointer type

# we cannot take a MTLBuffer's handle and work with that as it were a pointer to memory.
# instead, the Metal APIs always take the original handle and an offset parameter.

struct MtlPtr{T}
    buffer::MTLBuffer
    offset::UInt    # in bytes

    # the managed allocation this pointer points into, if any
    managed::Union{Nothing,Managed}

    function MtlPtr{T}(buffer::MTLBuffer, offset=0, managed=nothing) where {T}
        new(buffer, offset, managed)
    end
end
MtlPtr{T}(managed::Managed, offset=0) where {T} = MtlPtr{T}(managed.buffer, offset, managed)

Base.eltype(::Type{<:MtlPtr{T}}) where {T} = T

# like a `Ptr`, an `MtlPtr` can outlive the memory it points to, so don't message the buffer
Base.show(io::IO, ptr::MtlPtr) =
    print(io, typeof(ptr), "(buffer=", repr(UInt(pointer(ptr.buffer))),
          ", offset=", ptr.offset % Int, ")")

# limited arithmetic
Base.:(+)(x::MtlPtr{T}, y::Integer) where {T} = MtlPtr{T}(x.buffer, x.offset+y, x.managed)
Base.:(-)(x::MtlPtr{T}, y::Integer) where {T} = MtlPtr{T}(x.buffer, x.offset-y, x.managed)
Base.:(+)(x::Integer, y::MtlPtr{T}) where {T} = y + x


# take ownership of the memory behind `ptrs` for `bq`, unless another queue may still be
# using some of it. in that case, that memory is returned so that the caller can wait for
# it (without holding any locks) and try again. the caller must hold the `submission_lock`.
function try_take_ownership!(bq::BatchedCommandQueue, ptrs::MtlPtr...)
    for ptr in ptrs
        managed = ptr.managed
        managed === nothing || can_take_ownership(managed, bq) || return managed
    end
    for ptr in ptrs
        managed = ptr.managed
        managed === nothing || take_ownership!(managed, bq)
    end
    return nothing
end

# accessing memory from the CPU: wait for the GPU to finish using it
function Base.convert(::Type{Ptr{T}}, ptr::MtlPtr) where {T}
    managed = ptr.managed
    # private buffers have no CPU address, so let `MTLBuffer` throw the error
    (managed === nothing || managed.host_ptr == C_NULL) &&
        return convert(Ptr{T}, ptr.buffer) + ptr.offset
    maybe_synchronize(managed)
    convert(Ptr{T}, managed.host_ptr) + ptr.offset
end

# return the GPU virtual address, so that alignment checks like
# `UInt(ptr) % N == 0` work the same as for a regular Ptr. note that this is
# the GPU-side address, distinct from the CPU-side `contents` pointer.
Base.UInt(ptr::MtlPtr) = UInt(MTL.gpu_address(ptr.buffer)) + ptr.offset
Base.Int(ptr::MtlPtr) = Int(UInt(ptr))


## operations

# CPU -> GPU
#
# unless `async` is set, the caller may reuse the host memory once this returns, so a blit
# has to read from a copy of it, or finish before returning.
#
# the device and queue are only looked up when blitting, as those lookups would dominate
# small copies to shared memory. the methods taking a device are kept for existing callers.
function Base.unsafe_copyto!(dst::MtlPtr{T}, src::Ptr{T}, N::Integer;
                             queue=nothing, async::Bool=false) where T
    nbytes = N * aligned_sizeof(T)
    iszero(nbytes) && return dst
    large = nbytes >= 2^25

    if is_host_accessible(dst)
        # writing from the CPU is always valid, as converting to a `Ptr` waits for queued
        # work that uses the buffer. small uploads blit instead, to avoid that wait.
        if large || !cpu_write_may_wait(dst)
            unsafe_copyto!(convert(Ptr{T}, dst), src, N)
            return dst
        end
    end

    # the staging buffer can wrap the host memory if the caller keeps it alive and
    # unmodified, or if the blit finishes before returning. otherwise it holds a copy.
    can_wrap = MTL.can_alloc_nocopy(src, nbytes)
    dev = dst.buffer.device
    queue === nothing && (queue = global_queue(dev))

    # large uploads wait for the blit, so that queued ones don't keep copies alive. with
    # nothing queued, waiting only costs the blit, which is cheaper than copying all but
    # small sources.
    bq = batched_queue(queue)
    wait_for_blit = !async && (large || (can_wrap && nbytes >= 2^20 &&
                                         !Base.@lock(submission_lock, has_queued_work(bq))))

    nocopy = (async || wait_for_blit) && can_wrap
    tmp_buf = alloc(dev, nbytes, src; storage=SharedStorage, nocopy)
    blit_copy!(bq, dst, MtlPtr{T}(tmp_buf, 0), nbytes; async=!wait_for_blit)
    free(tmp_buf)    # the batch keeps it alive until the blit has completed
    return dst
end

# whether the memory behind `ptr` has a CPU address. a `Managed` caches that address, which
# avoids asking the buffer for its storage mode.
@inline function is_host_accessible(ptr::MtlPtr)
    managed = ptr.managed
    managed === nothing && return ptr.buffer.storageMode == MTL.MTLStorageModeShared
    return managed.host_ptr != C_NULL
end

# whether writing to `ptr` from the CPU may have to wait for queued work. this only picks
# between a memcpy and a blit, as converting to a `Ptr` waits when needed. the buffer stays
# dirty after that work has completed, until something waits for it, so check its queue.
function cpu_write_may_wait(ptr::MtlPtr)
    managed = ptr.managed
    managed === nothing && return false
    (Base.@atomic :acquire managed.dirty) || return false
    Base.@lock submission_lock begin
        queue = managed.queue
        queue !== nothing && has_queued_work(queue)
    end
end

# call with `submission_lock` held. command buffers submitted outside of the batch (e.g.,
# by MPS) only show up as the queue's last committed one.
function has_queued_work(bq::BatchedCommandQueue)
    (has_open_batch(bq) || !isempty(pending_commands(bq))) && return true
    last = MTL.last_committed(bq.queue)
    return last !== nothing && !MTL.is_completed(last)
end

# GPU -> CPU
function Base.unsafe_copyto!(dst::Ptr{T}, src::MtlPtr{T}, N::Integer;
                             queue=nothing, async::Bool=false) where T
    nbytes = N * aligned_sizeof(T)
    iszero(nbytes) && return dst
    if is_host_accessible(src)
        unsafe_copyto!(dst, convert(Ptr{T}, src), N)
        return dst
    end

    # stage through a shared buffer
    dev = src.buffer.device
    queue === nothing && (queue = global_queue(dev))
    nocopy = MTL.can_alloc_nocopy(dst, nbytes)
    tmp_buf = if nocopy
        alloc(dev, nbytes, dst; storage=SharedStorage, nocopy)
    else
        alloc(dev, nbytes; storage=SharedStorage)
    end
    unsafe_copyto!(dev, MtlPtr{T}(tmp_buf, 0), src, N;
                   queue, async=(nocopy && async))

    # copy from the shared buffer
    if !nocopy
        unsafe_copyto!(dst, convert(Ptr{T}, tmp_buf), N)
    end
    free(tmp_buf)
    return dst
end

Base.unsafe_copyto!(dev::MTLDevice, dst::MtlPtr{T}, src::Ptr{T}, N::Integer; kwargs...) where T =
    unsafe_copyto!(dst, src, N; kwargs...)
Base.unsafe_copyto!(dev::MTLDevice, dst::Ptr{T}, src::MtlPtr{T}, N::Integer; kwargs...) where T =
    unsafe_copyto!(dst, src, N; kwargs...)

# GPU -> GPU
# Split up copies > 2GiB to avoid silent failures when copying buffers > 4Gib
# to fix JuliaGPU/Metal.jl#710. Solution inspired by
# https://github.com/pytorch/pytorch/pull/126104
function Base.unsafe_copyto!(dev::MTLDevice, dst::MtlPtr{T}, src::MtlPtr{T}, N::Integer;
                             queue=global_queue(dev), async::Bool=false) where T
    nbytes = N * aligned_sizeof(T)
    nbytes > 0 || return dst

    # For small copies of Shared memory arrays, CPU memcpy avoids GPU command buffer overhead.
    # Otherwise, use GPU blit for large copies (>32MiB) where it's faster than CPU memcpy.
    if dst.buffer.storageMode == src.buffer.storageMode == MTL.MTLStorageModeShared && nbytes < 2^25
        unsafe_copyto!(convert(Ptr{T}, dst), convert(Ptr{T}, src), N)
        return dst
    end

    blit_copy!(batched_queue(queue), dst, src, nbytes; async)
    return dst
end

function blit_copy!(bq::BatchedCommandQueue, dst::MtlPtr, src::MtlPtr, nbytes::Integer;
                    async::Bool)
    while true
        conflict = encode_copy!(bq, dst, src, nbytes)
        conflict === nothing && break
        synchronize(conflict)
    end
    async ? maybe_autoflush!(bq) : synchronize(bq)
    return
end

function encode_copy!(bq::BatchedCommandQueue, dst::MtlPtr, src::MtlPtr,
                                       nbytes::Integer)
    Base.@lock submission_lock begin
        conflict = try_take_ownership!(bq, dst, src)
        conflict === nothing || return conflict

        chunk_size = 2^31
        enc = blit_encoder(bq)
        offset = 0
        while offset < nbytes
            transfer_bytes = min(nbytes - offset, chunk_size)
            append_copy!(enc, dst.buffer, dst.offset + offset,
                         src.buffer, src.offset + offset, transfer_bytes)
            offset += transfer_bytes
        end

        op = MTL.profile_metadata[] === nothing ? nothing :
             (; kind = :copy, name = "copyto!", bytes = Int(nbytes))
        record_operation!(bq, dst.buffer, src.buffer; bytes=nbytes, op=op)
    end
    return nothing
end

function unsafe_fill!(dev::MTLDevice, dst::MtlPtr{T}, value::Union{UInt8,Int8}, N::Integer;
                      queue=global_queue(dev), async::Bool=false) where T
    N > 0 || return dst
    nbytes = N * sizeof(T)

    bq = batched_queue(queue)
    while true
        conflict = encode_fill!(bq, dst, value, nbytes)
        conflict === nothing && break
        synchronize(conflict)
    end
    async ? maybe_autoflush!(bq) : synchronize(bq)
    return dst
end

function encode_fill!(bq::BatchedCommandQueue, dst::MtlPtr,
                                       value::Union{UInt8,Int8}, nbytes::Integer)
    Base.@lock submission_lock begin
        conflict = try_take_ownership!(bq, dst)
        conflict === nothing || return conflict

        enc = blit_encoder(bq)
        append_fillbuffer!(enc, dst.buffer, value, nbytes, dst.offset)

        op = MTL.profile_metadata[] === nothing ? nothing :
             (; kind = :fill, name = "fill!", bytes = Int(nbytes))
        record_operation!(bq, dst.buffer; bytes=nbytes, op=op)
    end
    return nothing
end

# TODO: Implement generic fill since mtBlitCommandEncoderFillBuffer is limiting
