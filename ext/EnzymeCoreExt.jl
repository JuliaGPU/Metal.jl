module EnzymeCoreExt

using Metal
import Metal: GPUCompiler, MetalBackend

using EnzymeCore
using EnzymeCore.EnzymeRules

EnzymeRules.inactive(::typeof(Metal.synchronize), args...; kwargs...) = nothing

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

function EnzymeRules.forward(config, ofn::Const{Type{AT}}, ::Type{RT},
                             uval::Annotation{UndefInitializer},
                             args...) where {AT<:MtlArray,RT}
    primargs = map(arg -> arg.val, args)
    forward_return(config, () -> ofn.val(uval.val, primargs...),
                   _ -> zeroed_shadow(AT, uval, primargs))
end

function EnzymeRules.augmented_primal(config, ofn::Const{Type{AT}}, ::Type{RT},
                                      uval::Annotation{UndefInitializer},
                                      args...) where {AT<:MtlArray,RT}
    primargs = map(arg -> arg.val, args)
    augmented_return(config, RT, () -> ofn.val(uval.val, primargs...)::AT,
                     _ -> zeroed_shadow(AT, uval, primargs))
end

function EnzymeRules.reverse(config, ofn::Const{Type{AT}}, ::Type{RT}, tape,
                             uval::Annotation{UndefInitializer},
                             args::Vararg{Annotation,N}) where {AT<:MtlArray,RT,N}
    return ntuple(_ -> nothing, Val(N + 1))
end

end
