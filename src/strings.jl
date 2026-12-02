"""
    UCS4String{N} <: AbstractString

A fixed-width UCS-4 string of `N` characters, as materialized from an [`Ucs4Datatype`](@ref)
array. It wraps the raw `NTuple{N, UInt32}` codepoints and is `isbitstype` with an identical
memory layout, so it reinterprets to and from the on-disk block bytes exactly like the tuple
would. The difference is purely in presentation: a `UCS4String` *displays* and *behaves* as a
Julia string rather than as raw `UInt32` codepoints.

```jldoctest
julia> s = ASDF.UCS4String((UInt32('h'), UInt32('i'), UInt32(0)))  # null-padded
"hi"

julia> s == "hi"
true
```

As a fixed-width string, trailing null (`\\0`) padding is treated as unused and excluded from
the string's length and contents. The full `N` codepoints are retained internally so the
on-disk representation round-trips unchanged.

See also: [`AsciiString`](@ref).
"""
struct UCS4String{N} <: AbstractString
    codes::NTuple{N, UInt32}
end

"""
    AsciiString{N} <: AbstractString

A fixed-width ASCII string of `N` characters, as materialized from an [`AsciiDatatype`](@ref)
array. The single-byte analogue of [`UCS4String`](@ref): it wraps the raw `NTuple{N, UInt8}`
bytes and is `isbitstype` with an identical memory layout, reinterpreting to and from the
on-disk block bytes exactly like the tuple would, while *displaying* and *behaving* as a Julia
string rather than as raw `UInt8` bytes.

```jldoctest
julia> s = ASDF.AsciiString((UInt8('h'), UInt8('i'), UInt8(0)))  # null-padded
"hi"

julia> s == "hi"
true
```

As with `UCS4String`, trailing null (`\\0`) padding is excluded from the string's length and
contents, while the full `N` bytes are retained internally so the on-disk representation
round-trips unchanged.
"""
struct AsciiString{N} <: AbstractString
    codes::NTuple{N, UInt8}
end

# Both ASDF string views share the same fixed-width, null-padded, one-codeunit-per-character
# `AbstractString` interface; only the code-unit type differs.
const ASDFString = Union{UCS4String, AsciiString}

# Number of significant characters, i.e. `N` minus any trailing null padding.
function significant_length(s::ASDFString)
    n = length(s.codes)
    @inbounds while n > 0 && s.codes[n] == 0
        n -= 1
    end
    return n
end

Base.ncodeunits(s::ASDFString) = significant_length(s)
Base.codeunit(::UCS4String) = UInt32
Base.codeunit(::AsciiString) = UInt8
function Base.codeunit(s::ASDFString, i::Integer)
    @boundscheck 1 <= i <= ncodeunits(s) || throw(BoundsError(s, i))
    return @inbounds s.codes[i]
end
Base.isvalid(s::ASDFString, i::Integer) = 1 <= i <= ncodeunits(s)
Base.length(s::ASDFString) = ncodeunits(s)
function Base.iterate(s::ASDFString, i::Int = 1)
    # State is the code-unit index, per the `AbstractString` interface (`getindex` calls
    # `iterate(s, i::Integer)`), so the significant length is rechecked each step.
    i > ncodeunits(s) && return nothing
    u = s.codes[i]
    isvalid(Char, u) || error("$(typeof(s)) contains an invalid Unicode codepoint $(repr(u)) at index $i")
    return (Char(u), i + 1)
end
