
function broadcastTensor(graph::MPSGraph, tensor::MPSGraphTensor, shape::MPSShape, name="broadcast")
    @objc [graph::id{MPSGraph} broadcastTensor:tensor::id{MPSGraphTensor}
                                      toShape:shape::id{MPSShape}
                                         name:name::id{NSString}]::MPSGraphTensor
end
function broadcastTensor(graph::MPSGraph, tensor::MPSGraphTensor, shapeTensor::MPSGraphTensor, name="broadcast")
    @objc [graph::id{MPSGraph} broadcastTensor:tensor::id{MPSGraphTensor}
                                 toShapeTensor:shapeTensor::id{MPSGraphTensor}
                                           name:name::id{NSString}]::MPSGraphTensor
end

function mps_axis(ndims::Integer, dim::Integer)
    1 <= dim <= ndims || throw(ArgumentError("dimension out of range"))
    return ndims - dim
end

mps_axis(shape::Tuple, dim::Integer) = mps_axis(length(shape), dim)

function castTensor(graph::MPSGraph, tensor::MPSGraphTensor, toType, name = "cast")
    @objc [graph::id{MPSGraph} castTensor:tensor::id{MPSGraphTensor}
                                    toType:toType::MPSDataType
                                      name:name::id{NSString}]::MPSGraphTensor
end

function reshapeTensor(graph::MPSGraph, tensor::MPSGraphTensor, shape::MPSShape,
                       name = "reshape")
    @objc [graph::id{MPSGraph} reshapeTensor:tensor::id{MPSGraphTensor}
                                   withShape:shape::id{MPSShape}
                                        name:name::id{NSString}]::MPSGraphTensor
end

# uses the swift name
complexConstant(graph::MPSGraph, n::Number, dataType) = complexConstant(graph::MPSGraph, reim(n)..., dataType)
function complexConstant(graph::MPSGraph, realPart::Number, imaginaryPart::Number, dataType)
    @objc [graph::id{MPSGraph} constantWithRealPart:realPart::Float64
                                      imaginaryPart:imaginaryPart::Float64
                                            dataType:dataType::MPSDataType]::MPSGraphTensor
end

function constantWithScalar(graph::MPSGraph, scalar::Number, dataType)
    @objc [graph::id{MPSGraph} constantWithScalar:scalar::Float64
                                         dataType:dataType::MPSDataType]::MPSGraphTensor
end

function matrixMultiplicationWithPrimaryTensor(graph::MPSGraph, primary::MPSGraphTensor, secondary::MPSGraphTensor, name = "matmul")
    @objc [graph::id{MPSGraph} matrixMultiplicationWithPrimaryTensor:primary::id{MPSGraphTensor}
                                                     secondaryTensor:secondary::id{MPSGraphTensor}
                                                                 name:name::id{NSString}]::MPSGraphTensor
end

function multiplicationWithPrimaryTensor(graph::MPSGraph, primary::MPSGraphTensor, secondary::MPSGraphTensor, name = "mul")
    @objc [graph::id{MPSGraph} multiplicationWithPrimaryTensor:primary::id{MPSGraphTensor}
                                               secondaryTensor:secondary::id{MPSGraphTensor}
                                                           name:name::id{NSString}]::MPSGraphTensor
end
function additionWithPrimaryTensor(graph::MPSGraph, primary::MPSGraphTensor, secondary::MPSGraphTensor, name = "add")
    @objc [graph::id{MPSGraph} additionWithPrimaryTensor:primary::id{MPSGraphTensor}
                                         secondaryTensor:secondary::id{MPSGraphTensor}
                                                     name:name::id{NSString}]::MPSGraphTensor
end

function maximumWithPrimaryTensor(graph::MPSGraph, primary::MPSGraphTensor, secondary::MPSGraphTensor, name = "max")
    @objc [graph::id{MPSGraph} maximumWithPrimaryTensor:primary::id{MPSGraphTensor}
                                        secondaryTensor:secondary::id{MPSGraphTensor}
                                                    name:name::id{NSString}]::MPSGraphTensor
end
function minimumWithPrimaryTensor(graph::MPSGraph, primary::MPSGraphTensor, secondary::MPSGraphTensor, name = "min")
    @objc [graph::id{MPSGraph} minimumWithPrimaryTensor:primary::id{MPSGraphTensor}
                                        secondaryTensor:secondary::id{MPSGraphTensor}
                                                    name:name::id{NSString}]::MPSGraphTensor
end
function maximumWithNaNPropagationWithPrimaryTensor(graph::MPSGraph, primary::MPSGraphTensor, secondary::MPSGraphTensor, name = "max")
    @objc [graph::id{MPSGraph} maximumWithNaNPropagationWithPrimaryTensor:primary::id{MPSGraphTensor}
                                                          secondaryTensor:secondary::id{MPSGraphTensor}
                                                                      name:name::id{NSString}]::MPSGraphTensor
end
function minimumWithNaNPropagationWithPrimaryTensor(graph::MPSGraph, primary::MPSGraphTensor, secondary::MPSGraphTensor, name = "min")
    @objc [graph::id{MPSGraph} minimumWithNaNPropagationWithPrimaryTensor:primary::id{MPSGraphTensor}
                                                          secondaryTensor:secondary::id{MPSGraphTensor}
                                                                      name:name::id{NSString}]::MPSGraphTensor
end

# `op(x, y)` for the operations that reductions and scans support, propagating NaN like
# Base (the NaN-propagating variants abort on integer tensors)
function binary_operation(graph::MPSGraph, op::Symbol, ::Type{T}, x::MPSGraphTensor,
                          y::MPSGraphTensor) where {T}
    if op === :sum
        additionWithPrimaryTensor(graph, x, y)
    elseif op === :product
        multiplicationWithPrimaryTensor(graph, x, y)
    elseif op === :maximum
        T <: AbstractFloat ? maximumWithNaNPropagationWithPrimaryTensor(graph, x, y) :
                             maximumWithPrimaryTensor(graph, x, y)
    elseif op === :minimum
        T <: AbstractFloat ? minimumWithNaNPropagationWithPrimaryTensor(graph, x, y) :
                             minimumWithPrimaryTensor(graph, x, y)
    else
        throw(ArgumentError("unsupported operation $op"))
    end
end

function transposeTensor(graph::MPSGraph, tensor::MPSGraphTensor, dimension, withDimension, name = "transpose")
    @objc [graph::id{MPSGraph} transposeTensor:tensor::id{MPSGraphTensor}
                                     dimension:dimension::NSUInteger
                                 withDimension:withDimension::NSUInteger
                                           name:name::id{NSString}]::MPSGraphTensor
end

function shapeOfTensor(graph::MPSGraph, tensor::MPSGraphTensor, name = "shapeOfTensor")
    @objc [graph::id{MPSGraph} shapeOfTensor:tensor::id{MPSGraphTensor}
                                        name:name::id{NSString}]::MPSGraphTensor
end

function identityWithTensor(graph::MPSGraph, tensor::MPSGraphTensor, name = "identity")
    @objc [graph::id{MPSGraph} identityWithTensor:tensor::id{MPSGraphTensor}
                                             name:name::id{NSString}]::MPSGraphTensor
end

function conjugateWithTensor(graph::MPSGraph, tensor::MPSGraphTensor, name = "conjugate")
    @objc [graph::id{MPSGraph} conjugateWithTensor:tensor::id{MPSGraphTensor}
                                              name:name::id{NSString}]::MPSGraphTensor
end

function negativeWithTensor(graph::MPSGraph, tensor::MPSGraphTensor, name = "negate")
    @objc [graph::id{MPSGraph} negativeWithTensor:tensor::id{MPSGraphTensor}
                                             name:name::id{NSString}]::MPSGraphTensor
end

function imaginaryPartOfTensor(graph::MPSGraph, tensor::MPSGraphTensor, name = "imaginarypart")
    @objc [graph::id{MPSGraph} imaginaryPartOfTensor:tensor::id{MPSGraphTensor}
                                                name:name::id{NSString}]::MPSGraphTensor
end

function realPartOfTensor(graph::MPSGraph, tensor::MPSGraphTensor, name = "realpart")
    @objc [graph::id{MPSGraph} realPartOfTensor:tensor::id{MPSGraphTensor}
                                           name:name::id{NSString}]::MPSGraphTensor
end

function complexTensorWithRealTensor(graph::MPSGraph, realTensor::MPSGraphTensor, imaginaryTensor::MPSGraphTensor, name="complex")
    @objc [graph::id{MPSGraph} complexTensorWithRealTensor:realTensor::id{MPSGraphTensor}
                                           imaginaryTensor:imaginaryTensor::id{MPSGraphTensor}
                                                       name:name::id{NSString}]::MPSGraphTensor
end

function scaledDotProductAttentionWithQueryTensor(graph::MPSGraph, Q::MPSGraphTensor,
                                                  K::MPSGraphTensor, V::MPSGraphTensor,
                                                  scale::Real, name = "sdpa")
    @objc [graph::id{MPSGraph} scaledDotProductAttentionWithQueryTensor:Q::id{MPSGraphTensor}
                                                              keyTensor:K::id{MPSGraphTensor}
                                                            valueTensor:V::id{MPSGraphTensor}
                                                                  scale:scale::Cfloat
                                                                   name:name::id{NSString}]::MPSGraphTensor
end
function scaledDotProductAttentionWithQueryTensor(graph::MPSGraph, Q::MPSGraphTensor,
                                                  K::MPSGraphTensor, V::MPSGraphTensor,
                                                  mask::MPSGraphTensor, scale::Real,
                                                  name = "sdpa")
    @objc [graph::id{MPSGraph} scaledDotProductAttentionWithQueryTensor:Q::id{MPSGraphTensor}
                                                              keyTensor:K::id{MPSGraphTensor}
                                                            valueTensor:V::id{MPSGraphTensor}
                                                             maskTensor:mask::id{MPSGraphTensor}
                                                                  scale:scale::Cfloat
                                                                   name:name::id{NSString}]::MPSGraphTensor
end


function sliceTensor(graph::MPSGraph, tensor::MPSGraphTensor, dimension::Int, start::Int, length::Int, name = "slice")
    return @objc [graph::id{MPSGraph} sliceTensor:tensor::id{MPSGraphTensor}
                                dimension:dimension::NSInteger
                                start:start::NSInteger
                                length:length::NSInteger
                                name:name::id{NSString}]::MPSGraphTensor
end

function concatTensors(graph::MPSGraph, tensors::NSArray, dimension::Int, name = "concat")
    return @objc [graph::id{MPSGraph} concatTensors:tensors::id{NSArray}
                                dimension:dimension::NSInteger
                                name:name::id{NSString}]::MPSGraphTensor
end
