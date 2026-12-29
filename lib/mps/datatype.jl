## Some extra definitions for MPSDataType defined in libmps.jl

# Conversions for MPSDataTypes with Julia equivalents
const jl_mps_to_typ = Dict{MPSDataType, DataType}()
for type in [
        :Bool, :UInt8, :UInt16, :UInt32, :UInt64, :Int8, :Int16, :Int32, :Int64,
        :Float16, :BFloat16, :Float32, (:ComplexF16, :MPSDataTypeComplexFloat16),
        (:ComplexF32, :MPSDataTypeComplexFloat32), (Complex{BFloat16}, :MPSDataTypeComplexBFloat16)
    ]
    jltype, mpstype = if type isa Symbol
        type, Symbol(:MPSDataType, type)
    else
        type
    end
    @eval Base.convert(::Type{MPSDataType}, ::Type{$jltype}) = $(mpstype)
    @eval jl_mps_to_typ[$(mpstype)] = $jltype
end
Base.convert(::Type{MPSDataType}, @nospecialize(T::Type)) =
    throw(ArgumentError("Metal Performance Shaders does not support element type $T"))
