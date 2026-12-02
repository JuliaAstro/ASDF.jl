"""
Identifies the compression algorithm used for a data block. Available variants:

| Scheme           | 4-byte key     | Backend                | Description                                                   |
| :--------------- | :------------- | :--------------------- | :------------------------------------------------------------ |
| `C_None`         | `\\0\\0\\0\\0` | --                     |  Fast I/O speed, no CPU overhead                              |
| `C_Blosc`        | `blsc`         | ChunkCodecLibBlosc.jl  | Multi-threaded, shuffle-aware, best with typed numeric arrays |
| `C_Blosc2`       | `bls2`         | See [Issue #49](https://github.com/JuliaIO/ChunkCodecs.jl/issues/49) | Like Blosc but supports more than 2 GB of data                |
| `C_Bzip2`        | `bzp2`         | ChunkCodecLibBzip2.jl  | Good ratio, moderate speed (default)                          |
| `C_Lz4`          | `lz4\\0`       | ChunkCodecLibLz4.jl    | Fastest decompression, Python-compatible                      |
| `C_Lz4F`         | `lz4f`         | ChunkCodecLibLz4.jl    | LZ4 frame format for non-Python consumers                     |
| `C_Xz`           | `xz\\0\\0`     | ChunkCodecLibLzma.jl   | Highest compression ratio, slowest                            |
| `C_Zlib`         | `zlib`         | ChunkCodecLibZlib.jl   | Broad compatibility                                           |
| `C_Zstd`         | `zstd`         | ChunkCodecLibZstd.jl   | Best ratio/speed trade-off                                    |

Only `zlib` and `bzp2` are defined by the ASDF standard. `lz4` follows the Python `asdf` implementation's built-in compressor, `blsc`/`bls2`/`lz4f`/`zstd` follow its [asdf-compression](https://github.com/asdf-format/asdf-compression) extension, and `xz` has no Python counterpart.
"""
@enum Compression C_None C_Blosc C_Blosc2 C_Bzip2 C_Lz4 C_Lz4F C_Xz C_Zlib C_Zstd

const compression_keys = Dict{Compression, Vector{UInt8}}(
    C_None => UInt8[0, 0, 0, 0],
    C_Blosc => Vector{UInt8}("blsc"),
    C_Blosc2 => Vector{UInt8}("bls2"),
    C_Bzip2 => Vector{UInt8}("bzp2"),
    C_Lz4 => Vector{UInt8}("lz4\0"),
    C_Lz4F => Vector{UInt8}("lz4f"),
    C_Xz => Vector{UInt8}("xz\0\0"),
    C_Zlib => Vector{UInt8}("zlib"),
    C_Zstd => Vector{UInt8}("zstd"),
)
if !all(length(val) == 4 for val in values(compression_keys))
    error("Invalid entry in `compression_keys`, please ensure all values have length 4.")
end
const compression_enums = Dict{Vector{UInt8}, Compression}(
    value => key for (key, value) in compression_keys
)

################################################################################
# Decoding

"""
    decompress(data::AbstractVector{UInt8}, compression::Compression, data_size::Integer)

Decodes the stored bytes of a block. `data_size` is the size its header declares for the decoded data.
"""
function decompress(data::AbstractVector{UInt8}, compression::Compression, data_size::Integer)
    if compression == C_None
        # do nothing, the block is uncompressed
    elseif compression == C_Lz4
        # TODO: Once an `LZ4ASDFCodec` is upstreamed to ChunkCodecs.jl,
        # this could be added to the uniform codec branches below.
        # https://github.com/JuliaAstro/ASDF.jl/issues/72
        data = decode_Lz4(data, Int(data_size))
    else
        if compression == C_Blosc
            codec = BloscCodec()
        elseif compression == C_Bzip2
            codec = BZ2Codec()
        elseif compression == C_Lz4F
            codec = LZ4FrameCodec()
        elseif compression == C_Xz
            codec = XZCodec()
        elseif compression == C_Zlib
            codec = ZlibCodec()
        elseif compression == C_Zstd
            codec = ZstdCodec()
        else
            error("Invalid compression format found: $compression")
        end
        d_size = Int64(data_size)
        data = decode(codec, data; max_size = d_size, size_hint = d_size)
    end
    return data
end

################################################################################
# Encoding

"""
    compress(input::AbstractVector{UInt8}, compression::Compression; typesize::Int)

Encodes the bytes of a block. `typesize` is the size in bytes of one element, which `C_Blosc` shuffles by.
"""
function compress(input::AbstractVector{UInt8}, compression::Compression; typesize::Int)
    if compression == C_None
        data = input
    elseif compression == C_Lz4
        data = encode_Lz4(input)
    else
        if compression == C_Blosc
            encode_options = BloscEncodeOptions(; clevel = 9, doshuffle = 2, typesize, compressor = "zstd")
        elseif compression == C_Bzip2
            encode_options = BZ2EncodeOptions(; blockSize100k = 9)
        elseif compression == C_Lz4F
            encode_options = LZ4FrameEncodeOptions(; compressionLevel = 12, blockSizeID = 7)
        elseif compression == C_Xz
            encode_options = XZEncodeOptions(; preset = UInt32(6))
        elseif compression == C_Zlib
            encode_options = ZlibEncodeOptions(; level = 9)
        elseif compression == C_Zstd
            encode_options = ZstdEncodeOptions(; compressionLevel = 22)
        else
            error("`array` has invalid state: `compression` field has value not specified in `Compression` enum.")
        end
        data = encode(encode_options, input)
    end
    return data
end

################################################################################
# Chunked LZ4

# `lz4\0` blocks, as written by Python asdf's built-in `lz4` compressor: a concatenation of chunks
# `[UInt32 big-endian n][n bytes]`, where the n bytes are the numcodecs LZ4 format
# (Int32 little-endian decoded size + raw LZ4 block), i.e. `lz4.block.compress(store_size=True)`.
const LZ4_CHUNK_SIZE = 1 << 22 # Python asdf's default `compression_block_size`

function decode_Lz4(data::AbstractVector{UInt8}, data_size::Int)
    out = sizehint!(UInt8[], data_size)
    pos = 1
    while pos <= length(data)
        pos + 3 <= length(data) || error("Truncated LZ4 chunk header at byte $pos")
        n = Int(big2native_U32(@view data[pos:(pos + 3)]))
        pos + 3 + n <= length(data) || error("LZ4 chunk at byte $pos extends past the end of the block")
        chunk = @view data[(pos + 4):(pos + 3 + n)]
        append!(out, decode(LZ4NumcodecsCodec(), chunk; max_size = data_size - length(out)))
        pos += 4 + n
    end
    return out
end

function encode_Lz4(input::AbstractVector{UInt8}; chunk_size::Integer = LZ4_CHUNK_SIZE)
    out = UInt8[]
    for start in 1:chunk_size:length(input)
        chunk = @view input[start:min(start + chunk_size - 1, end)]
        encoded = encode(LZ4NumcodecsEncodeOptions(; compressionLevel = 12), chunk)
        append!(out, native2big_U32(length(encoded)), encoded)
    end
    return out
end
