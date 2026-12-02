"""
    ASDF.Byteorder

Represents the byte order of array data stored in a block. Available variants:

- `Byteorder_little` : Little-endian
- `Byteorder_big`: Big-endian
"""
@enum Byteorder Byteorder_little Byteorder_big
const byteorder_string_dict = Dict{Byteorder, String}(Byteorder_little => "little", Byteorder_big => "big")
const string_byteorder_dict = Dict{String, Byteorder}(val => key for (key, val) in byteorder_string_dict)

"""
    ASDF.Byteorder(str::AbstractString)::Byteorder

Convenience conversion for [`ASDF.Byteorder`](@ref).
Inverse of [`Base.string(byteorder::Byteorder)`](@ref).

# Examples

```jldoctest
julia> ASDF.Byteorder("little")
Byteorder_little::Byteorder = 0
```
"""
Byteorder(str::AbstractString) = string_byteorder_dict[str]

"""
    string(byteorder::Byteorder)::AbstractString

Convenience conversion for [`ASDF.Byteorder`](@ref).
Inverse of [`ASDF.Byteorder(str::AbstractString)`](@ref).

# Examples

```jldoctest
julia> string(ASDF.Byteorder_little)
"little"
```
"""
Base.string(byteorder::Byteorder) = byteorder_string_dict[byteorder]
Base.show(io::IO, byteorder::Byteorder) = show(io, string(byteorder))

"""
    host_byteorder

Native byte order of the running machine, detected at load time. Defined by [`ASDF.Byteorder`](@ref).
"""
const host_byteorder = reinterpret(UInt8, UInt16[1])[1] == 1 ? Byteorder_little : Byteorder_big

################################################################################
# Integers in a fixed byte order

big2native_U8(bytes::AbstractVector{UInt8}) = bytes[1]
big2native_U16(bytes::AbstractVector{UInt8}) = (UInt16(bytes[1]) << 8) | bytes[2]
big2native_U32(bytes::AbstractVector{UInt8}) = (UInt32(big2native_U16(@view bytes[1:2])) << 16) | big2native_U16(@view bytes[3:4])
big2native_U64(bytes::AbstractVector{UInt8}) = (UInt64(big2native_U32(@view bytes[1:4])) << 32) | big2native_U32(@view bytes[5:8])
# Read a 4-byte little-endian UInt32 (used for lz4.block store_size prefix)
little2native_U32(bytes::AbstractVector{UInt8}) =
    UInt32(bytes[1]) | (UInt32(bytes[2]) << 8) | (UInt32(bytes[3]) << 16) | (UInt32(bytes[4]) << 24)

native2big_U8(val::UInt8) = UInt8[val]
native2big_U16(val::UInt16) = UInt8[(val >>> 0x08) & 0xff, (val >>> 0x00) & 0xff]
native2big_U32(val::UInt32) = UInt8[
    (val >>> 0x18) & 0xff, (val >>> 0x10) & 0xff,
    (val >>> 0x08) & 0xff, (val >>> 0x00) & 0xff,
]
function native2big_U64(val::UInt64)
    return UInt8[
        (val >>> 0x38) & 0xff,
        (val >>> 0x30) & 0xff,
        (val >>> 0x28) & 0xff,
        (val >>> 0x20) & 0xff,
        (val >>> 0x18) & 0xff,
        (val >>> 0x10) & 0xff,
        (val >>> 0x08) & 0xff,
        (val >>> 0x00) & 0xff,
    ]
end
native2big_U8(val::Integer) = native2big_U8(UInt8(val))
native2big_U16(val::Integer) = native2big_U16(UInt16(val))
native2big_U32(val::Integer) = native2big_U32(UInt32(val))
native2big_U64(val::Integer) = native2big_U64(UInt64(val))
