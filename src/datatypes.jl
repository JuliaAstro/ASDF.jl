"""
Maps ASDF datatype strings to Julia types. Note this is unrelated to `Base.DataType`. Defined mappings:

| ASDF string             | Julia type              |
| :---------------------- | :---------------------- |
| `bool8`                 | `Bool`                  |
| `int8` ... `int128`     | `Int8` ... `Int128`     |
| `uint8` ... `uint128`   | `UInt8` ... `UInt128`   |
| `float16` ... `float64` | `Float16` ... `Float64` |
| `complex32`             |  `Complex{Float16}`     |
| `complex64`             |  `Complex{Float32}`     |
| `complex128`            |  `Complex{Float64}`     |
"""
@enum Datatype begin
    Datatype_bool8
    Datatype_int8
    Datatype_int16
    Datatype_int32
    Datatype_int64
    Datatype_int128
    Datatype_uint8
    Datatype_uint16
    Datatype_uint32
    Datatype_uint64
    Datatype_uint128
    Datatype_float16
    Datatype_float32
    Datatype_float64
    Datatype_complex32
    Datatype_complex64
    Datatype_complex128
end

const datatype_string_dict = Dict{Datatype, String}(
    Datatype_bool8 => "bool8",
    Datatype_int8 => "int8",
    Datatype_int16 => "int16",
    Datatype_int32 => "int32",
    Datatype_int64 => "int64",
    Datatype_int128 => "int128",
    Datatype_uint8 => "uint8",
    Datatype_uint16 => "uint16",
    Datatype_uint32 => "uint32",
    Datatype_uint64 => "uint64",
    Datatype_uint128 => "uint128",
    Datatype_float16 => "float16",
    Datatype_float32 => "float32",
    Datatype_float64 => "float64",
    Datatype_complex32 => "complex32",
    Datatype_complex64 => "complex64",
    Datatype_complex128 => "complex128",
)
const string_datatype_dict = Dict{String, Datatype}(val => key for (key, val) in datatype_string_dict)
const datatype_type_dict = Dict{Datatype, Type}(
    Datatype_bool8 => Bool,
    Datatype_int8 => Int8,
    Datatype_int16 => Int16,
    Datatype_int32 => Int32,
    Datatype_int64 => Int64,
    Datatype_int128 => Int128,
    Datatype_uint8 => UInt8,
    Datatype_uint16 => UInt16,
    Datatype_uint32 => UInt32,
    Datatype_uint64 => UInt64,
    Datatype_uint128 => UInt128,
    Datatype_float16 => Float16,
    Datatype_float32 => Float32,
    Datatype_float64 => Float64,
    Datatype_complex32 => Complex{Float16},
    Datatype_complex64 => Complex{Float32},
    Datatype_complex128 => Complex{Float64},
)
const type_datatype_dict = Dict{Type, Datatype}(val => key for (key, val) in datatype_type_dict)

Datatype(str::AbstractString) = string_datatype_dict[str]
Base.string(datatype::Datatype) = datatype_string_dict[datatype]
Base.show(io::IO, datatype::Datatype) = show(io, string(datatype))

Base.Type(datatype::Datatype) = datatype_type_dict[datatype]
Datatype(type::Type) = type_datatype_dict[type]

################################################################################
# Strings

"""
    AsciiDatatype(length::Int)

An ASDF fixed-length ASCII string datatype, corresponding to the `["ascii", N]` form in
the ASDF datatype spec. Each element occupies exactly `length` bytes, one byte per
character (all codepoints < 128).

The corresponding `isbitstype` Julia type is `NTuple{N, UInt8}`. Byte order is irrelevant for
this type since each character is a single byte. When an array of this datatype is materialized
with [`Base.getindex(ndarray::NDArray)`](@ref), each element is presented as an
[`AsciiString`](@ref): a thin `AbstractString` view over those bytes, with identical contents.

See also: [`Ucs4Datatype`](@ref), [`AsciiString`](@ref), [`parse_asdf_datatype`](@ref).
"""
struct AsciiDatatype
    length::Int  # Bytes (1 per char)
end

"""
    Ucs4Datatype(length::Int)

An ASDF fixed-length UCS-4 string datatype, corresponding to the `["ucs4", N]` form in
the ASDF datatype spec. Each element occupies exactly `4 * length` bytes, with each
character encoded as a 4-byte UInt32 in the array's declared byte order.

The corresponding `isbitstype` Julia type is `NTuple{N, UInt32}`. When an array of this
datatype is materialized with [`Base.getindex(ndarray::NDArray)`](@ref), each element is
presented as a [`UCS4String`](@ref): a thin `AbstractString` view over those codepoints that
displays and behaves as a Julia string, with identical bytes.

See also: [`AsciiDatatype`](@ref), [`UCS4String`](@ref), [`parse_asdf_datatype`](@ref).
"""
struct Ucs4Datatype
    length::Int  # Characters (4 bytes each)
end

"""
    Base.Type(dt::AsciiDatatype) -> NTuple{N, UInt8}

Return the Julia `isbitstype` corresponding to an ASDF string datatype, suitable for use
with `reinterpret` and `sizeof`. `N` is the number of characters (`dt.length`).
"""
Base.Type(dt::AsciiDatatype) = NTuple{dt.length, UInt8}

"""
    Base.Type(dt::Ucs4Datatype) -> NTuple{N, UInt32}

Return the Julia `isbitstype` corresponding to an ASDF string datatype, suitable for use
with `reinterpret` and `sizeof`. `N` is the number of characters (`dt.length`).
"""
Base.Type(dt::Ucs4Datatype) = NTuple{dt.length, UInt32}

################################################################################
# Structured records

"""
    StructuredField(name::String, datatype::Union{Datatype, AsciiDatatype, Ucs4Datatype}, byteorder::Byteorder)

A single named field within a [`StructuredDatatype`](@ref).
Corresponds to one entry in the ASDF `datatype` list when it takes the dict form:

```yaml
- {name: x,     datatype: float32,    byteorder: little}
- {name: label, datatype: [ascii, 8], byteorder: little}
```

`byteorder` specifies the byte order for this field specifically, overriding the ndarray's
top-level `byteorder`. For [`AsciiDatatype`](@ref) fields, `byteorder` is stored but
ignored during byte-swapping since single bytes have no endianness.
"""
struct StructuredField
    name::String
    datatype::Union{Datatype, AsciiDatatype, Ucs4Datatype}
    byteorder::Byteorder
end

"""
    StructuredDatatype(fields::Vector{StructuredField})

An ASDF compound datatype consisting of named fields, corresponding to
the list-of-dicts form of the `datatype` key in an ndarray:

```yaml
datatype:
- {name: x,     datatype: float32,    byteorder: little}
- {name: y,     datatype: float32,    byteorder: little}
- {name: label, datatype: [ascii, 4], byteorder: little}
```

The corresponding Julia type (returned by `Base.Type`) is a `NamedTuple` with one field per entry,
e.g., `@NamedTuple{x::Float32, y::Float32, label::NTuple{4,UInt8}}`.
This type is `isbitstype`, so `reinterpret`, `sizeof`, and `bswap` all work correctly on it.

See also: [`StructuredField`](@ref), [`parse_asdf_datatype`](@ref).
"""
struct StructuredDatatype
    fields::Vector{StructuredField}
end

"""
    Base.Type(sd::StructuredDatatype) -> NamedTuple type

Return the `NamedTuple` type corresponding to a structured ASDF datatype.
Field names and types are derived from `sd.fields` in order.

# Example

```julia
sd = StructuredDatatype(
    [
        StructuredField("x",     Datatype_float32, Byteorder_little),
        StructuredField("label", AsciiDatatype(4), Byteorder_little),
    ]
)

Base.Type(sd) == @NamedTuple{x::Float32, label::NTuple{4, UInt8}}
```
"""
function Base.Type(sd::StructuredDatatype)
    names = Tuple(Symbol(f.name) for f in sd.fields)
    types = Tuple{(Type(f.datatype) for f in sd.fields)...}
    return NamedTuple{names, types}
end

################################################################################
# Properties

"""
    itemsize(datatype) -> Int

Number of bytes one element of `datatype` occupies in a block. ASDF, like NumPy, packs
the fields of a [`StructuredDatatype`](@ref) record back to back, while the `NamedTuple` from
`Type(datatype)` may pad them for alignment, so a record's `itemsize` can be smaller than its `sizeof`.
"""
itemsize(dt) = sizeof(Type(dt))
itemsize(dt::StructuredDatatype) = sum(itemsize(f.datatype) for f in dt.fields; init = 0)

"""
    materialized_eltype(datatype) -> Type

Julia element type produced by materializing an array of the given ASDF `datatype`. This is
[`UCS4String{N}`](@ref UCS4String) for [`Ucs4Datatype`](@ref), [`AsciiString{N}`](@ref AsciiString)
for [`AsciiDatatype`](@ref), and `Type(datatype)` otherwise.
"""
materialized_eltype(dt) = Type(dt)
materialized_eltype(dt::Ucs4Datatype) = UCS4String{dt.length}
materialized_eltype(dt::AsciiDatatype) = AsciiString{dt.length}

"""
    uses_float16(dt) -> Bool

Whether the datatype `dt` (including any nested field of a [`StructuredDatatype`](@ref))
is or contains a `Float16`. The `float16` scalar datatype was only added to the ndarray
schema in version 1.1.0, so such arrays must be tagged `!core/ndarray-1.1.0` rather than
`!core/ndarray-1.0.0`. `complex32` is `Complex{Float16}`, so it counts too.
"""
uses_float16(dt::Datatype) = dt === Datatype_float16 || dt === Datatype_complex32
uses_float16(::Union{AsciiDatatype, Ucs4Datatype}) = false
uses_float16(dt::StructuredDatatype) = any(uses_float16(f.datatype) for f in dt.fields)

"""
    min_ndarray_version(datatype) -> VersionNumber

Lowest `!core/ndarray-X.Y.Z` schema version that can represent `datatype`: `float16` (and
`complex32`, which contains it) require 1.1.0; every other datatype is valid from 1.0.0. Used by
the reader to reject arrays whose tag is too old for their datatype. (The writer always emits
1.1.0, the schema version of the `#ASDF_STANDARD 1.6.0` files it produces.)
"""
min_ndarray_version(datatype) = uses_float16(datatype) ? v"1.1.0" : v"1.0.0"

################################################################################
# Conversions

"""
    asdf_datatype_yaml(dt) -> Union{String, Vector}

Serialize an ASDF datatype to its YAML-representable form.
"""
asdf_datatype_yaml

asdf_datatype_yaml(dt::Datatype) = string(dt)  # "float32", "uint8", etc.
asdf_datatype_yaml(dt::AsciiDatatype) = ["ascii", dt.length]
asdf_datatype_yaml(dt::Ucs4Datatype) = ["ucs4", dt.length]

function asdf_datatype_yaml(dt::StructuredDatatype)
    return map(dt.fields) do f
        # To-do: replace with OrderedDict after https://github.com/JuliaAstro/ASDF.jl/pull/26
        Dict("name" => f.name, "datatype" => asdf_datatype_yaml(f.datatype), "byteorder" => string(f.byteorder))
    end
end

"""
    parse_asdf_datatype(val) -> Union{Datatype, AsciiDatatype, Ucs4Datatype, StructuredDatatype}

Parse a raw YAML datatype value into its corresponding ASDF datatype:

- `AbstractString` (e.g. `"float32"`) --> [`Datatype`](@ref)
- 2-element `AbstractVector` (e.g. `["ascii", 4]`) --> [`AsciiDatatype`](@ref) or [`Ucs4Datatype`](@ref)
- `AbstractVector` of dicts --> [`StructuredDatatype`](@ref)

Field-level `datatype` values within a structured dtype are parsed recursively,
so `["ascii", N]` is valid as a field type.

This is the inverse of [`asdf_datatype_yaml`](@ref).
"""
parse_asdf_datatype

parse_asdf_datatype(val::AbstractString) = Datatype(val)

function parse_asdf_datatype(val::AbstractVector)
    # 2-element [kind, length] form: ["ascii", 4] or ["ucs4", 4]
    if length(val) == 2 && val[1] isa AbstractString && val[2] isa Integer
        n = Int(val[2])
        if val[1] == "ascii"
            return AsciiDatatype(n)
        elseif val[1] == "ucs4"
            return Ucs4Datatype(n)
        else
            throw(ArgumentError("Unknown string datatype kind: $(val[1])"))
        end
    end
    fields = map(val) do d
        name = d["name"]::String
        dt = parse_asdf_datatype(d["datatype"])
        bo = haskey(d, "byteorder") ? Byteorder(d["byteorder"]::String) : host_byteorder
        StructuredField(name, dt, bo)
    end
    return StructuredDatatype(fields)
end

"""
    infer_asdf_datatype(T::Type) --> Union{Datatype, AsciiDatatype, Ucs4Datatype, StructuredDatatype}

Infer the ASDF datatype from a Julia element type, used when writing arrays:

- `NTuple{N, UInt8}` or [`AsciiString{N}`](@ref AsciiString) --> [`AsciiDatatype(N)`](@ref AsciiDatatype)
- `NTuple{N, UInt32}` or [`UCS4String{N}`](@ref UCS4String) --> [`Ucs4Datatype(N)`](@ref Ucs4Datatype)
- `NamedTuple` --> [`StructuredDatatype`](@ref) with fields inferred recursively
- Any other type --> [`Datatype`](@ref) via the existing `type_datatype_dict` lookup

Errors if `T` is not representable as an ASDF datatype.

See also: [`asdf_datatype_yaml`](@ref).
"""
function infer_asdf_datatype(T::Type)::Union{Datatype, AsciiDatatype, Ucs4Datatype, StructuredDatatype}
    if T <: NTuple{N, UInt8} where {N}
        return AsciiDatatype(fieldcount(T))
    elseif T <: NTuple{N, UInt32} where {N}
        return Ucs4Datatype(fieldcount(T))
    elseif T <: NamedTuple
        fields = map(fieldnames(T), fieldtypes(T)) do name, FT
            StructuredField(string(name), infer_asdf_datatype(FT), host_byteorder)
        end
        return StructuredDatatype(collect(fields))
    else
        return Datatype(T)  # existing dict lookup, errors on unknown types
    end
end

# `UCS4String{N}`/`AsciiString{N}` round-trip to the datatypes they were materialized from; the
# width `N` is the type parameter, recovered directly by dispatch (the inverse of `materialized_eltype`).
infer_asdf_datatype(::Type{UCS4String{N}}) where {N} = Ucs4Datatype(N)
infer_asdf_datatype(::Type{AsciiString{N}}) where {N} = AsciiDatatype(N)
