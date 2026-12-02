"""
    ASDF.to_tree(value)

Convert one package-owned value to an ASDF-compatible tree node.

Packages extend this shallow hook for their own types. A method must return a
supported scalar, mapping, vector, [`ASDF.TaggedMapping`](@ref),
[`ASDF.TaggedSequence`](@ref), [`ASDF.TaggedScalar`](@ref), or
[`ASDF.NDArrayWrapper`](@ref). ASDF recursively converts values nested in the
returned node while writing a file. The fallback returns `value` unchanged.
"""
to_tree(value) = value

function _convert_tree(value, active = Base.IdSet{Any}())
    # Plain scalars have neither hooks nor children, so they skip the cycle guard.
    value isa Union{Nothing, Bool, Int, Float64, String} && return _convert_tree_children(value, active)
    value in active && throw(ArgumentError("cyclic ASDF write conversion involving $(typeof(value)) is not supported"))
    if length(active) ≥ 1000
        throw(
            ArgumentError(
                "ASDF write conversion is nested more than 1000 levels deep at $(typeof(value)); " *
                    "check for an ASDF.to_tree method that never returns a supported node"
            )
        )
    end
    push!(active, value)
    try
        converted = to_tree(value)
        return converted === value ? _convert_tree_children(value, active) : _convert_tree(converted, active)
    finally
        delete!(active, value)
    end
end

_convert_tree_children(value::Union{Nothing, Integer, AbstractString, Date, DateTime}, active) = value
_convert_tree_children(value::AbstractFloat, active) = YAMLScalar(yaml_float_string(value))
_convert_tree_children(value::Symbol, active) = String(value)
_convert_tree_children(value::Complex, active) = TaggedScalar(complex_tag, complex_string(value))
_convert_tree_children(value::NDArray, active) = value
_convert_tree_children(value::NamedTuple, active) = OrderedDict{Any, Any}(
    String(key) => _convert_tree(item, active) for (key, item) in pairs(value)
)
_convert_tree_children(value::Tuple, active) = [_convert_tree(item, active) for item in value]

# Chunked output is not implemented, so a loaded chunked array is written back as one contiguous
# block, the same way `YAML._print(::NDArray)` writes a loaded plain array.
_convert_tree_children(value::ChunkedNDArray, active) = NDArrayWrapper(value[]; compression = C_None)

_convert_tree_children(value::ASDFLibrary, active) = value

# Reject arrays that cannot be stored inline here, before `write_file` opens the file.
function _convert_tree_children(value::NDArrayWrapper, active)
    value.inline || return value
    array = value.array
    # The ndarray schema requires inline `data` to be a list, and Python `asdf` also refuses.
    ndims(array) == 0 && throw(ArgumentError("a 0-dimensional array cannot be stored inline; use `inline = false`"))
    # Inline elements are YAML scalars, which YAML.jl reads back only as booleans, `Int64`s, and floats.
    if !(eltype(array) <: Union{Integer, AbstractFloat})
        throw(ArgumentError("an array of $(eltype(array)) cannot be stored inline; use `inline = false`"))
    end
    if eltype(array) <: UInt64 && any(>(typemax(Int64)), array)
        throw(ArgumentError("`UInt64` values above `typemax(Int64)` cannot be stored inline; use `inline = false`"))
    end
    return value
end

function _convert_tree_children(value::TaggedMapping, active)
    return TaggedMapping(value.tag, _convert_tree_children(value.value, active))
end

function _convert_tree_children(value::TaggedSequence, active)
    return TaggedSequence(value.tag, _convert_tree_children(value.value, active))
end

function _convert_tree_children(value::AbstractDict, active)
    converted = OrderedDict{Any, Any}()
    for (key, item) in value
        key isa Symbol && (key = String(key))
        if !(key isa Union{Integer, AbstractString})
            throw(
                ArgumentError(
                    "ASDF mapping key $(repr(key)) has unsupported type $(typeof(key)); " *
                        "keys must be booleans, integers, strings, or symbols"
                )
            )
        end
        # `:a` and `"a"` are distinct Julia keys but the same YAML key.
        if haskey(converted, key)
            throw(
                ArgumentError(
                    "ASDF mapping key $(repr(key)) occurs more than once after key normalization"
                )
            )
        end
        converted[key] = _convert_tree(item, active)
    end
    return converted
end

_convert_tree_children(value::AbstractVector, active) = [_convert_tree(item, active) for item in value]
function _convert_tree_children(value::AbstractArray, active)
    throw(
        ArgumentError(
            "ASDF metadata arrays must be vectors; " *
                "wrap $(typeof(value)) in ASDF.NDArrayWrapper to write an N-dimensional array"
        )
    )
end
function _convert_tree_children(value, active)
    throw(
        ArgumentError(
            "value of type $(typeof(value)) is not supported by the ASDF writer; " *
                "convert it to a supported value or, for a type you own, define ASDF.to_tree(::$(typeof(value)))"
        )
    )
end
