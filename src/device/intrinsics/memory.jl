export MtlThreadGroupArray, MtlDynamicThreadGroupArray

"""
    MtlThreadGroupArray(::Type{T}, dims)

Create an array local to each threadgroup launched during kernel execution.
"""
@inline function MtlDynamicThreadGroupArray(::Type{T}, dims) where {T}
    # len = prod(dims)
    # NOTE: this relies on const-prop to forward the literal length to the generator.
    #       maybe we should include the size in the type, like StaticArrays does?
    ptr = emit_dynamic_threadgroup_memory(T)
    MtlDeviceArray(dims, ptr)
end

# get a pointer to the dynamic threadgroup memory, whose length is set at launch time
@llvmgenerated builder function emit_dynamic_threadgroup_memory(::Type{T}
                                                                )::Core.LLVMPtr{T,AS.ThreadGroup} where {T}
    T_ptr = convert(LLVMType, Core.LLVMPtr{T,AS.ThreadGroup})

    # the global lives in the constant address space and holds the pointer to the threadgroup
    # memory, which Metal binds to it (GPUCompiler emits it as an `air.global_binding`). with
    # typed pointers, point to `T`, so that the binding describes the element type.
    gv_typ = if supports_typed_pointers(LLVM.context())
        LLVM.PointerType(convert(LLVMType, T), AS.ThreadGroup)
    else
        T_ptr
    end
    gv = GlobalVariable(current_module(builder), gv_typ, "dyn_threadgroup_memory",
                        AS.Constant)
    gv.linkage = LLVM.Linkage.Internal
    gv.initializer = UndefValue(gv_typ)
    gv.alignment = 8
    gv.constant = true
    gv.unnamed_addr = LLVM.UnnamedAddr.Global
    gv.externally_initialized = true

    ptr = load!(builder, gv_typ, gv)
    gv_typ == T_ptr ? ptr : bitcast!(builder, ptr, T_ptr)
end


"""
    MtlThreadGroupArray(T, dims)

Allocate an array of element type `T` and size `dims` in threadgroup memory, and return it as
an [`MtlDeviceArray`](@ref). Every threadgroup gets its own array, shared by its threads. The
size has to be a compile-time constant (e.g., a literal, or derived from type parameters),
the memory is uninitialized, and a kernel can use at most 32 KiB of threadgroup memory.

Use [`threadgroup_barrier`](@ref) with `Metal.MemoryFlagThreadGroup` between writing the
array and reading what other threads wrote:

```julia
function reverse_kernel(a)
    i = thread_position_in_threadgroup().x
    tmp = MtlThreadGroupArray(Float32, 64)
    tmp[i] = a[i]
    threadgroup_barrier(Metal.MemoryFlagThreadGroup)
    a[i] = tmp[65 - i]
    return
end
```
"""
@inline function MtlThreadGroupArray(::Type{T}, dims) where {T}
    len = prod(dims)
    # NOTE: this relies on const-prop to forward the literal length to the generator.
    #       maybe we should include the size in the type, like StaticArrays does?
    ptr = emit_threadgroup_memory(T, Val(len))
    MtlDeviceArray(dims, ptr)
end

# get a pointer to threadgroup memory, with known (static) or zero length (dynamic)
@llvmgenerated builder function emit_threadgroup_memory(::Type{T}, ::Val{len}=Val(0)
                                                        )::Core.LLVMPtr{T,AS.ThreadGroup} where {T,len}
    # XXX: as long as LLVMPtr is emitted as i8*, it doesn't make sense to type the GV
    eltyp = LLVM.Int8Type()
    T_ptr = convert(LLVMType, Core.LLVMPtr{T,AS.ThreadGroup})

    # arrays of isbits unions keep one selector byte per element past the data
    nbytes = len * aligned_sizeof(T) + (Base.isbitsunion(T) ? len : 0)

    # create the global variable. align and pad it to 4 bytes, so that GPUCompiler can
    # implement 8- and 16-bit atomics on the containing 32-bit word.
    gv_typ = LLVM.ArrayType(eltyp, cld(nbytes, 4) * 4)
    gv = GlobalVariable(current_module(builder), gv_typ, "threadgroup_memory", AS.ThreadGroup)
    if len > 0
        gv.linkage = LLVM.Linkage.Internal
        gv.initializer = UndefValue(gv_typ)
    end
    gv.alignment = max(element_alignment(T), 4)

    ptr = gep!(builder, gv_typ, gv, [ConstantInt(0), ConstantInt(0)])
    bitcast!(builder, ptr, T_ptr)
end
