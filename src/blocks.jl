"""
    block_magic_token

The 4-byte sentinel `UInt8[0xd3, 0x42, 0x4c, 0x4b]`.
"""
const block_magic_token = UInt8[0xd3, 0x42, 0x4c, 0x4b] # "\323BLK"

"""
    BlockHeader

Parsed representation of a single ASDF binary block header.

Every binary block in an ASDF file begins with a fixed-layout header that describes the
block's compression, size, and integrity checksum. `BlockHeader` captures all decoded fields
from that header, together with the `IO` handle and file position needed to subsequently
read the block's data payload.

# Fields

| Field               | Description |
| :------------------ | :---------- |
| `io`                | The open file handle from which the block's data can be read. |
| `position`          | Absolute byte offset of the block magic token within `io`. |
| `token`             | 4-byte magic token. Always equal to [`block_magic_token`](@ref) (`\\323BLK`). |
| `header_size`       | Size of the extended header region in bytes (excludes the 6-byte prefix). |
| `flags`             | Block flags. Bit 0 (`0x1`) indicates a streamed block (not currently supported). |
| `compression`       | 4-byte compression key (e.g. `"zstd"`, `"bzp2"`). |
| `allocated_size`    | Number of bytes allocated in the file for this block's data (≥ `used_size`). |
| `used_size`         | Number of bytes of (compressed) data actually written. |
| `data_size`         | Number of bytes of the *uncompressed* data. |
| `checksum`          | 16-byte MD5 digest of the compressed data, or all zeros if omitted. |
| `validate_checksum` | When `true`, [`ASDF.read_block`](@ref) verifies the MD5 digest before returning data. |

# File layout

The block occupies the following byte range within `io`, starting at `position`:

|                                |                      |             |
| :--                            | :--                  | :--         |
| `[position]`                   | 4 bytes              | magic token |
| `[position + 4]`               | 2 bytes              | header_size (big-endian UInt16) |
| `[position + 6]`               | header_size bytes    | extended header fields |
| `[position + 6 + header_size]` | allocated_size bytes | data payload |

The extended header (always 48 bytes in the current implementation) contains, in
order: `flags` (4 B), `compression` (4 B), `allocated_size` (8 B), `used_size` (8 B),
`data_size` (8 B), and `checksum` (16 B).

All multi-byte integers in the header are stored in **big-endian** byte order.
"""
struct BlockHeader
    io::IO
    position::Int64
    token::AbstractVector{UInt8} # length 4
    header_size::UInt16
    flags::UInt32
    compression::AbstractVector{UInt8} # length 4
    allocated_size::UInt64
    used_size::UInt64
    data_size::UInt64
    checksum::AbstractVector{UInt8} # length 16
    validate_checksum::Bool
end

"""
    LazyBlockHeaders

A mutable container holding the complete list of [`ASDF.BlockHeader`](@ref) values scanned
from an ASDF file, shared by reference with every [`ASDF.NDArray`](@ref) and
[`ASDF.ChunkedNDArray`](@ref) constructed during parsing.

# Reference sharing

Every [`ASDF.NDArray`](@ref) created during parsing of a given file holds a reference to
the same `LazyBlockHeaders` instance. When `ndarray[]` is called, it indexes into
`lazy_block_headers.block_headers` using the array's zero-based `source` field:

```julia
header = ndarray.lazy_block_headers.block_headers[ndarray.source + 1]
data = ASDF.read_block(header)
```

Because `block_headers` is populated after all `NDArray` objects are constructed, no array
needs to be updated individually when block scanning completes. The shared mutable reference
propagates the result automatically.

# Mutability

`LazyBlockHeaders` is a `mutable struct` solely to allow `block_headers` to be assigned
after construction. The field is written exactly once per file load, immediately after
`YAML.load` within [`ASDF.load_file`](@ref) returns. It is never modified again during
normal use. Treat it as effectively immutable after [`load_file`](@ref) returns.
"""
mutable struct LazyBlockHeaders
    block_headers::Vector{BlockHeader}
    LazyBlockHeaders() = new(BlockHeader[])
end

################################################################################
# Reading

find_first_block(io::IO) = find_next_block(io, Int64(0))
function find_next_block(io::IO, pos::Int64)
    sz = 10 * 1000 * 1000
    buffer = Array{UInt8}(undef, sz)

    block_range = nothing
    while true
        seek(io, pos)
        nb = readbytes!(io, buffer)
        block_range = blockstart = findfirst(block_magic_token, @view buffer[1:(nb - 1)])
        block_range !== nothing && break
        did_reach_eof = eof(io)
        if did_reach_eof
            # We found nothing
            return nothing
        end
        pos += nb - (length(block_magic_token) - 1)
    end

    # Found a block header
    block_start = pos + first(block_range) - 1
    return block_start
end

"""
    read_block_header(io::IO, position::Int64; validate_checksum::Bool)

Constructs an [`ASDF.BlockHeader`](@ref) by parsing the file at a given offset.
"""
function read_block_header(io::IO, position::Int64; validate_checksum::Bool)
    # Read block header
    max_header_size = 6 + 48
    header = Array{UInt8}(undef, max_header_size)
    seek(io, position)
    nb = readbytes!(io, header)
    if nb != length(header)
        error("Number of bytes read from stream does not match length of header")
    end

    # Decode block header
    token = @view header[1:4]
    header_size = big2native_U16(@view header[5:6])
    flags = big2native_U32(@view header[7:10])
    compression = @view header[11:14]
    allocated_size = big2native_U64(@view header[15:22])
    used_size = big2native_U64(@view header[23:30])
    data_size = big2native_U64(@view header[31:38])
    checksum = @view header[39:54]

    if token != block_magic_token
        error("Block does not start with magic number")
    end

    STREAMED = Bool(flags & 0x01)
    # We don't handle streamed blocks yet
    if STREAMED
        error("ASDF.jl does not yet support streamed blocks")
    end

    if allocated_size < used_size
        error("ASDF file header incorrectly specifies amount of space to use")
    end

    return BlockHeader(
        io, position, token, header_size, flags, compression,
        allocated_size, used_size, data_size, checksum, validate_checksum
    )
end

"""
    find_all_blocks(io::IO, pos::Int64 = Int64(0); validate_checksum::Bool)

Scans an `IO` stream and returns all [`ASDF.BlockHeader`](@ref) values found.
"""
function find_all_blocks(io::IO, pos::Int64 = Int64(0); validate_checksum::Bool)
    headers = BlockHeader[]
    pos = find_next_block(io, pos)
    while pos !== nothing
        header = read_block_header(io, pos; validate_checksum)
        push!(headers, header)
        pos = Int64(header.position + 6 + header.header_size + header.allocated_size)
        pos = find_next_block(io, pos)
    end
    return headers
end

"""
    read_block(header::BlockHeader)

Uses an [`ASDF.BlockHeader`](@ref) to read, verify, and decompress the data payload.
"""
function read_block(header::BlockHeader)
    isopen(header.io) || throw(ArgumentError("Cannot read block data: the file has been closed"))
    block_data_start = header.position + 6 + header.header_size
    seek(header.io, block_data_start)
    data = Array{UInt8}(undef, header.used_size)
    nb = readbytes!(header.io, data)
    if nb != length(data)
        error("Number of bytes read from `header` does not match length of `data`")
    end

    # Check checksum
    if header.validate_checksum && any(!iszero, header.checksum)
        actual_checksum = md5(data)
        if any(actual_checksum != header.checksum)
            error("Checksum mismatch in ASDF file header")
        end
    end

    # Decompress data
    # TODO: Read directly from file
    data = decompress(data, compression_enums[header.compression], header.data_size)
    data::AbstractVector{UInt8}

    if length(data) != header.data_size
        error("Actual data size different from declared data size in header.")
    end

    return data
end

################################################################################
# Writing

"""
    write_block(
        io::IO, input::AbstractVector{UInt8}, compression::Compression;
        lz4_layout::Symbol, typesize::Int
    )

Writes `input` to `io` as one binary block: the header that [`ASDF.read_block_header`](@ref) parses,
followed by the data, compressed with [`ASDF.compress`](@ref).
The block is stored uncompressed if compressing it would not make it smaller.
"""
function write_block(
        io::IO, input::AbstractVector{UInt8}, compression::Compression;
        lz4_layout::Symbol, typesize::Int
    )
    pos = position(io)

    max_header_size = 6 + 48
    header = Array{UInt8}(undef, max_header_size)
    # # Skip the header.; the real header will be
    # # written later once its contents are known
    # skip(io, length(header))

    token = block_magic_token
    header_size = 48
    flags = 0               # not streamed
    compression_key = compression_keys[compression]

    data_size = UInt64(length(input))

    # TODO: Write directly to file
    data = compress(input, compression; lz4_layout, typesize)

    # Don't compress unless it reduces the size
    if length(data) >= length(input)
        compression_key = compression_keys[C_None]
        data = input
    end

    # We need the standard, dense layout
    data::AbstractVector{UInt8}
    data::Union{DenseArray, Base.ReinterpretArray{<:Any, <:Any, <:Any, <:DenseArray}}

    used_size = length(data)
    allocated_size = used_size
    checksum = Vector{UInt8}(md5(data))

    # Fill header
    header[1:4] .= token
    header[5:6] .= native2big_U16(header_size)
    header[7:10] .= native2big_U32(flags)
    header[11:14] .= compression_key
    header[15:22] .= native2big_U64(allocated_size)
    header[23:30] .= native2big_U64(used_size)
    header[31:38] .= native2big_U64(data_size)
    header[39:54] .= checksum

    # Write header
    # endpos = position(io)
    # seek(io, pos)
    write(io, header)
    # seek(io, endpos)

    # Write data
    write(io, data)

    # Check consistency
    endpos = position(io)
    @assert endpos == pos + 6 + header_size + allocated_size # Ending position matches number of bytes written
    return nothing
end

"""
    write_block_index(io::IO, positions)

Writes the block index, the YAML document that ends a file and lists the offset
of every block in `positions`.
"""
function write_block_index(io::IO, positions)
    println(io, "#ASDF BLOCK INDEX")
    println(io, "%YAML 1.1")
    println(io, "---")
    print(io, "[")
    for pos in positions
        print(io, pos, ",")
    end
    println(io, "]")
    println(io, "...")
    return nothing
end
