module EnzymeCoreExt

using Metal
import Metal: GPUCompiler, MetalBackend

using EnzymeCore
using EnzymeCore.EnzymeRules

EnzymeRules.inactive(::typeof(Metal.synchronize), args...; kwargs...) = nothing
# compiling a kernel has no derivative; launching it is differentiated by the rules below
EnzymeRules.inactive(::typeof(Metal.mtlfunction), args...; kwargs...) = nothing

# used by KernelAbstractions' Enzyme extension to differentiate its kernels on the device
function EnzymeCore.compiler_job_from_backend(::MetalBackend, @nospecialize(F::Type),
                                              @nospecialize(TT::Type))
    mi = GPUCompiler.methodinstance(F, TT)
    return GPUCompiler.CompilerJob(mi, Metal.compiler_config(Metal.device()))
end


## rule results

# Most rules below return a primal and a shadow for each batch lane, of which the config
# says which are needed. These helpers assemble the return value of a rule from a thunk
# computing the primal and a function computing the shadow of lane `i`.

@inline function forward_return(config, primal::P, shadow::S) where {P,S}
    width = EnzymeRules.width(config)
    if EnzymeRules.needs_primal(config) && EnzymeRules.needs_shadow(config)
        if width == 1
            Duplicated(primal(), shadow(1))
        else
            BatchDuplicated(primal(), ntuple(shadow, Val(width)))
        end
    elseif EnzymeRules.needs_shadow(config)
        width == 1 ? shadow(1) : ntuple(shadow, Val(width))
    elseif EnzymeRules.needs_primal(config)
        primal()
    else
        nothing
    end
end

@inline function augmented_return(config, ::Type{RT}, primal::P, shadow::S,
                                  tape=nothing) where {RT,P,S}
    width = EnzymeRules.width(config)
    p = EnzymeRules.needs_primal(config) ? primal() : nothing
    s = if EnzymeRules.needs_shadow(config)
        width == 1 ? shadow(1) : ntuple(shadow, Val(width))
    else
        nothing
    end
    return EnzymeRules.AugmentedReturn{EnzymeRules.primal_type(config, RT),
                                       EnzymeRules.shadow_type(config, RT),
                                       typeof(tape)}(p, s, tape)
end


## array construction

# Allocating goes through the allocator's cache, which Enzyme can't differentiate. The shadow
# of a new array is zeroed bytewise, like Enzyme zeroes the shadows of CPU allocations:
# `zero(T)` is not defined for an arbitrary isbits struct. (Arrays of isbits unions aren't
# supported: their shadow would also need the type selectors of the primal.)

@inline function zeroed_shadow(::Type{AT}, uval, primargs) where {AT}
    shadow = AT(uval.val, primargs...)::AT
    fill!(reinterpret(UInt8, vec(shadow)), 0x00)
    return shadow
end

function EnzymeRules.forward(config, ofn::Const{<:Type{AT}}, ::Type{RT},
                             uval::Annotation{UndefInitializer},
                             args...) where {AT<:MtlArray,RT}
    primargs = map(arg -> arg.val, args)
    forward_return(config, () -> ofn.val(uval.val, primargs...),
                   _ -> zeroed_shadow(AT, uval, primargs))
end

function EnzymeRules.augmented_primal(config, ofn::Const{<:Type{AT}}, ::Type{RT},
                                      uval::Annotation{UndefInitializer},
                                      args...) where {AT<:MtlArray,RT}
    primargs = map(arg -> arg.val, args)
    augmented_return(config, RT, () -> ofn.val(uval.val, primargs...)::AT,
                     _ -> zeroed_shadow(AT, uval, primargs))
end

function EnzymeRules.reverse(config, ofn::Const{<:Type{AT}}, ::Type{RT}, tape,
                             uval::Annotation{UndefInitializer},
                             args::Vararg{Annotation,N}) where {AT<:MtlArray,RT,N}
    return ntuple(_ -> nothing, Val(N + 1))
end


## copies

# Copies between `MtlArray`s, and between an `MtlArray` and an `Array`, query the device of
# the arrays and may encode a blit command, both through Objective-C calls that Enzyme can't
# differentiate. The tangent of the
# copied range is copied along with it; in reverse, the cotangent of the destination range
# moves to the source range. Only floating-point elements, and complex elements with
# floating-point components, are supported.

const CopyEltype = Union{AbstractFloat,Complex{<:AbstractFloat}}

# the shadow of lane `i`, or `nothing` if it carries no derivative: a `Const`, or with
# runtime activity, a shadow that is the primal itself (and mustn't be written to)
@inline function copy_shadow(x::Annotation, config, i)
    x isa Const && return nothing
    dval = EnzymeRules.width(config) == 1 ? x.dval : x.dval[i]
    EnzymeRules.runtime_activity(config) && dval === x.val && return nothing
    return dval
end

# the shadow returned for the destination. With runtime activity, a constant one is its own
# shadow; without, there is no shadow that wouldn't let a derivative be written to the primal.
@inline function returned_shadow(dest::Annotation, config, i)
    if dest isa Const
        EnzymeRules.runtime_activity(config) && return dest.val
        throw(ArgumentError("The result of `copyto!` to a constant destination is used as " *
                            "differentiable; make the destination `Duplicated`, or enable " *
                            "runtime activity"))
    end
    return EnzymeRules.width(config) == 1 ? dest.dval : dest.dval[i]
end

for (Dest, Src) in ((MtlArray, MtlArray), (MtlArray, Array), (Array, MtlArray))
    @eval begin
        function EnzymeRules.forward(config, func::Const{typeof(copyto!)}, ::Type{RT},
                                     dest::Annotation{<:$Dest{T}}, doffs::Annotation{<:Integer},
                                     src::Annotation{<:$Src{T}}, soffs::Annotation{<:Integer},
                                     n::Annotation{<:Integer}) where {RT,T<:CopyEltype}
            func.val(dest.val, doffs.val, src.val, soffs.val, n.val)
            for i in 1:(iszero(n.val) ? 0 : EnzymeRules.width(config))
                ddest = copy_shadow(dest, config, i)
                ddest === nothing && continue
                dsrc = copy_shadow(src, config, i)
                if dsrc === nothing
                    fill!(view(vec(ddest), doffs.val:doffs.val+n.val-1), zero(T))
                else
                    func.val(ddest, doffs.val, dsrc, soffs.val, n.val)
                end
            end
            forward_return(config, () -> dest.val, i -> returned_shadow(dest, config, i))
        end

        function EnzymeRules.augmented_primal(config, func::Const{typeof(copyto!)},
                                              ::Type{RT}, dest::Annotation{<:$Dest{T}},
                                              doffs::Annotation{<:Integer},
                                              src::Annotation{<:$Src{T}},
                                              soffs::Annotation{<:Integer},
                                              n::Annotation{<:Integer}) where {RT,T<:CopyEltype}
            func.val(dest.val, doffs.val, src.val, soffs.val, n.val)
            augmented_return(config, RT, () -> dest.val, i -> returned_shadow(dest, config, i))
        end

        function EnzymeRules.reverse(config, func::Const{typeof(copyto!)}, ::Type{RT}, tape,
                                     dest::Annotation{<:$Dest{T}}, doffs::Annotation{<:Integer},
                                     src::Annotation{<:$Src{T}}, soffs::Annotation{<:Integer},
                                     n::Annotation{<:Integer}) where {RT,T<:CopyEltype}
            for i in 1:(iszero(n.val) ? 0 : EnzymeRules.width(config))
                ddest = copy_shadow(dest, config, i)
                ddest === nothing && continue
                # take the cotangent out of the destination before adding it to the
                # source, which may overlap the destination
                dsrc = copy_shadow(src, config, i)
                if dsrc !== nothing
                    tmp = similar(dsrc, n.val)
                    func.val(tmp, 1, ddest, doffs.val, n.val)
                end
                fill!(view(vec(ddest), doffs.val:doffs.val+n.val-1), zero(T))
                if dsrc !== nothing
                    view(vec(dsrc), soffs.val:soffs.val+n.val-1) .+= tmp
                end
            end
            return (nothing, nothing, nothing, nothing, nothing)
        end
    end
end


## kernel launches

# A kernel launch is differentiated by launching a meta-kernel instead, which differentiates
# the kernel function on the device. For reverse mode, the forward meta-kernel stores one
# tape entry per thread in an `MtlArray`, which the reverse meta-kernel then consumes.
#
# The meta-kernels are launched with the annotated host arguments: converting an annotation
# converts its primal and shadow (EnzymeCore's Adapt extension), so the launch makes the
# buffers of both available to the GPU. The callable is treated as constant, so a closure
# capturing an array to differentiate is not supported.

# the device-side mode inherits the settings of `config` (runtime activity, strong zero)
@inline split_mode(config, ::Val{ModifiedBetween}) where {ModifiedBetween} =
    EnzymeRules.set_config(ReverseSplitModified(ReverseSplitWithPrimal, Val(ModifiedBetween)),
                           config)

function metaf(config, f, args::Vararg{Any,N}) where {N}
    EnzymeCore.autodiff_deferred(EnzymeRules.set_config(Forward, config), Const(f), Const, args...)
    return
end

function meta_augf(config, f, mb::Val, tape::MtlDeviceArray{TapeType},
                   args::Vararg{Any,N}) where {TapeType,N}
    forward, _ = EnzymeCore.autodiff_deferred_thunk(split_mode(config, mb), TapeType,
                                                    Const{Core.Typeof(f)}, Const{Nothing},
                                                    map(typeof, args)...)
    @inbounds tape[thread_index()] = forward(Const(f), args...)[1]
    return
end

function meta_revf(config, f, mb::Val, tape::MtlDeviceArray{TapeType},
                   args::Vararg{Any,N}) where {TapeType,N}
    _, reverse = EnzymeCore.autodiff_deferred_thunk(split_mode(config, mb), TapeType,
                                                    Const{Core.Typeof(f)}, Const{Nothing},
                                                    map(typeof, args)...)
    reverse(Const(f), args..., @inbounds tape[thread_index()])
    return
end

# linear index of the current thread across the whole grid, starting at 1
@inline function thread_index()
    pos = thread_position_in_grid()
    # (`grid_size` is only set for stage-in kernels)
    sz = threads_per_grid()
    return pos.x + (pos.y - 1) * sz.x + (pos.z - 1) * sz.x * sz.y
end

launch_meta(meta, launch_kwargs, compiler_kwargs, args...) =
    (Metal.kernel_pipeline(meta, Val(true), launch_kwargs, compiler_kwargs, args...); nothing)

# an `Active` argument needs a derivative returned from `reverse`, which would have to be
# accumulated over all threads. Enzyme also passes scalars that the caller declared `Const`
# as `Active` to rules on callable objects, so we can't tell those apart.
function check_activity(f, args)
    for arg in args
        arg isa Active && throw(ArgumentError(
            "Differentiating kernel $f with respect to a scalar argument is not supported; " *
            "pass the scalar in an array instead"))
    end
end

# the callable is passed to the meta-kernels as a constant, so values it captures can't be
# differentiated. (a kernel object can't be checked: the rules below return it as its own
# shadow, but it was checked when compiled through `kernel_pipeline`.)
function check_callable(f::Annotation)
    f isa Const || throw(ArgumentError(
        "Differentiating with respect to values captured by kernel $(f.val) is not supported; " *
        "pass them as arguments instead"))
end

function augmented_launch(config, f::F, mb::Val, launch_kwargs, compiler_kwargs,
                          args::Vararg{Any,N}) where {F,N}
    check_activity(f, args)
    # the tape type has to be determined for the target the meta-kernels are compiled for
    mi = GPUCompiler.methodinstance(typeof(identity), Tuple{Float32})
    job = GPUCompiler.CompilerJob(mi, Metal.compiler_config(Metal.device(); compiler_kwargs...))
    TapeType = EnzymeCore.tape_type(
        job, split_mode(config, mb), Const{Core.Typeof(Metal.mtlconvert(f))}, Const{Nothing},
        map(arg -> Core.Typeof(Metal.mtlconvert(arg)), args)...)
    isbitstype(TapeType) || throw(ArgumentError(
        "Cannot differentiate kernel $f in reverse mode: its tape type $TapeType is not a bits type"))

    groups = Metal.MTL.MTLSize(get(launch_kwargs, :groups, 1))
    threads = Metal.MTL.MTLSize(get(launch_kwargs, :threads, 1))
    dims = (groups.width, groups.height, groups.depth, threads.width, threads.height, threads.depth)
    tape = MtlArray{TapeType}(undef, mapreduce(Int, Base.checked_mul, dims))
    launch_meta(meta_augf, launch_kwargs, compiler_kwargs, config, f, mb, tape, args...)
    return tape
end

reverse_launch(config, f, mb::Val, tape, launch_kwargs, compiler_kwargs, args...) =
    launch_meta(meta_revf, launch_kwargs, compiler_kwargs, config, f, mb, tape, args...)


### `@metal`

const KernelPipeline = typeof(Metal.kernel_pipeline)

# `overwritten(config)` covers `(kernel_pipeline, f, Val(launch), launch_kwargs,
# compiler_kwargs, args...)`, whereas the meta-kernels differentiate `f(args...)`
@inline function pipeline_overwritten(config)
    ow = EnzymeRules.overwritten(config)
    return Val((ow[2], ow[6:end]...))
end

# the kernel object is inactive; it is returned as both primal and shadow
primal_kernel(f, compiler_kwargs, args) =
    Metal.kernel_pipeline(f.val, Val(false), (;), compiler_kwargs.val, map(arg -> arg.val, args)...)

function EnzymeRules.forward(config, ::Const{KernelPipeline}, ::Type{RT}, f::Annotation,
                             ::Const{Val{launch}}, launch_kwargs::Annotation{<:NamedTuple},
                             compiler_kwargs::Annotation{<:NamedTuple},
                             args::Vararg{Annotation,N}) where {RT,launch,N}
    check_callable(f)
    if launch
        launch_meta(metaf, launch_kwargs.val, compiler_kwargs.val, config, f.val, args...)
    end
    compile() = primal_kernel(f, compiler_kwargs, args)
    return forward_return(config, compile, _ -> compile())
end

function EnzymeRules.augmented_primal(config, ::Const{KernelPipeline}, ::Type{RT},
                                      f::Annotation, ::Const{Val{launch}},
                                      launch_kwargs::Annotation{<:NamedTuple},
                                      compiler_kwargs::Annotation{<:NamedTuple},
                                      args::Vararg{Annotation,N}) where {RT,launch,N}
    check_callable(f)
    tape = if launch
        augmented_launch(config, f.val, pipeline_overwritten(config), launch_kwargs.val,
                         compiler_kwargs.val, args...)
    end
    compile() = primal_kernel(f, compiler_kwargs, args)
    return augmented_return(config, RT, compile, _ -> compile(), tape)
end

function EnzymeRules.reverse(config, ::Const{KernelPipeline}, ::Type{RT}, tape,
                             f::Annotation, ::Const{Val{launch}},
                             launch_kwargs::Annotation{<:NamedTuple},
                             compiler_kwargs::Annotation{<:NamedTuple},
                             args::Vararg{Annotation,N}) where {RT,launch,N}
    if launch
        reverse_launch(config, f.val, pipeline_overwritten(config), tape, launch_kwargs.val,
                       compiler_kwargs.val, args...)
    end
    return ntuple(_ -> nothing, Val(N + 4))
end


### kernel objects

# A kernel object, from `@metal launch=false` or `mtlfunction`, is launched by calling it
# with the unconverted arguments. Its `source` is the callable before conversion. The kernel
# object doesn't record the compiler options it was compiled with, so the meta-kernels use
# the default ones.

function EnzymeRules.forward(config, kernel::Annotation{<:Metal.HostKernel},
                             ::Type{Const{Nothing}}, args::Vararg{Annotation,N};
                             kwargs...) where {N}
    launch_meta(metaf, values(kwargs), (;), config, kernel.val.source, args...)
    return
end

function EnzymeRules.augmented_primal(config, kernel::Annotation{<:Metal.HostKernel},
                                      ::Type{Const{Nothing}}, args::Vararg{Annotation,N};
                                      kwargs...) where {N}
    # `overwritten(config)` covers `(kernel, args...)`, matching `(f, args...)`
    tape = augmented_launch(config, kernel.val.source, Val(EnzymeRules.overwritten(config)),
                            values(kwargs), (;), args...)
    return EnzymeRules.AugmentedReturn{Nothing,Nothing,typeof(tape)}(nothing, nothing, tape)
end

function EnzymeRules.reverse(config, kernel::Annotation{<:Metal.HostKernel},
                             ::Type{Const{Nothing}}, tape, args::Vararg{Annotation,N};
                             kwargs...) where {N}
    reverse_launch(config, kernel.val.source, Val(EnzymeRules.overwritten(config)), tape,
                   values(kwargs), (;), args...)
    return ntuple(_ -> nothing, Val(N))
end

end
