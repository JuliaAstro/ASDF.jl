"""
Identifies the compression algorithm used for a data block. Available variants:

| Scheme           | 4-byte key     | Backend                | Description                                                   |
| :--------------- | :------------- | :--------------------- | :------------------------------------------------------------ |
| `C_None`         | `\\0\\0\\0\\0` | --                     |  Fast I/O speed, no CPU overhead                              |
| `C_Blosc`        | `blsc`         | ChunkCodecLibBlosc.jl  | Multi-threaded, shuffle-aware, best with typed numeric arrays |
| `C_Blosc2`       | `bls2`         | See [Issue #49](https://github.com/JuliaIO/ChunkCodecs.jl/issues/49) | Like Blosc but supports more than 2 GB of data                |
| `C_Bzip2`        | `bzp2`         | ChunkCodecLibBzip2.jl  | Good ratio, moderate speed (default)                          |
| `C_Lz4` (:block) | `lz4\\0`       | ChunkCodecLibLz4.jl    | Fastest decompression, Python-compatible                      |
| `C_Lz4` (:frame) | `lz4\\0`       | ChunkCodecLibLz4.jl    | LZ4 frame format for non-Python consumers                     |
| `C_Xz`           | `xz\\0\\0`     | ChunkCodecLibLzma.jl   | Highest compression ratio, slowest                            |
| `C_Zlib`         | `zlib`         | ChunkCodecLibZlib.jl   | Broad compatibility                                           |
| `C_Zstd`         | `zstd`         | ChunkCodecLibZstd.jl   | Best ratio/speed trade-off                                    |
"""
@enum Compression C_None C_Blosc C_Blosc2 C_Bzip2 C_Lz4 C_Xz C_Zlib C_Zstd

const compression_keys = Dict{Compression, Vector{UInt8}}(
    C_None => UInt8[0, 0, 0, 0],
    C_Blosc => Vector{UInt8}("blsc"),
    C_Blosc2 => Vector{UInt8}("bls2"),
    C_Bzip2 => Vector{UInt8}("bzp2"),
    C_Lz4 => Vector{UInt8}("lz4\0"),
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
        data = decode_Lz4(data)
    else
        if compression == C_Blosc
            codec = BloscCodec()
        elseif compression == C_Bzip2
            codec = BZ2Codec()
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

function decode_Lz4(data)
    if (# LZ4 Frame magic bytes 04 22 4D 18
            length(data) >= 4 &&
                data[1] == 0x04 && data[2] == 0x22 &&
                data[3] == 0x4D && data[4] == 0x18
        )
        return decode(LZ4FrameCodec(), data)
    else
        # If the data was originally created from Python's ASDF, then it will be in block instead of frame layout,
        # where each chunk is:
        #
        #   [4 bytes, big-endian]    compressed chunk size (the ASDF envelope)
        #   [4 bytes, little-endian] uncompressed chunk size (lz4.block store_size=True prefix)
        #   [N bytes]                raw LZ4 block payload
        #
        # lz4.block.compress() defaults to store_size=True, which prepends the
        # uncompressed size as a little-endian uint32. LZ4BlockCodec expects only
        # the raw block, so both the outer BE envelope and the inner LE prefix must
        # be stripped, with the LE value used as the uncompressed_size hint.

        out = UInt8[]
        pos = 1

        while pos <= length(data)
            # Outer ASDF envelope: big-endian compressed chunk size
            compressed_chunk_size = Int(big2native_U32(@view data[pos:(pos + 3)]))
            pos += 4
            # Inner lz4.block store_size=True prefix: little-endian uncompressed size
            uncompressed_chunk_size = Int(little2native_U32(@view data[pos:(pos + 3)]))
            pos += 4
            # Raw LZ4 block payload (compressed_chunk_size includes the 4-byte LE prefix)
            payload_len = compressed_chunk_size - 4
            payload = @view data[pos:(pos + payload_len - 1)]
            pos += payload_len
            chunk = decode(
                LZ4BlockCodec(), payload;
                max_size = uncompressed_chunk_size, size_hint = uncompressed_chunk_size,
            )
            append!(out, chunk)
        end

        return out
    end
end

################################################################################
# Encoding

"""
    compress(
        input::AbstractVector{UInt8}, compression::Compression;
        lz4_layout::Symbol, typesize::Int
    )

Encodes the bytes of a block. `lz4_layout` selects the layout of `C_Lz4` data (see
[`ASDF.NDArrayWrapper`](@ref)), and `typesize` is the size in bytes of one element,
which `C_Blosc` shuffles by.
"""
function compress(
        input::AbstractVector{UInt8}, compression::Compression;
        lz4_layout::Symbol, typesize::Int
    )
    if compression == C_None
        data = input
    elseif compression == C_Lz4 && lz4_layout == :block
        data = encode_Lz4_block(input)
        #data = encode(LZ4BlockEncodeOptions(), input) # Not compatible with Python asdf
    else
        if compression == C_Blosc
            encode_options = BloscEncodeOptions(; clevel = 9, doshuffle = 2, typesize, compressor = "zstd")
        elseif compression == C_Bzip2
            encode_options = BZ2EncodeOptions(; blockSize100k = 9)
        elseif compression == C_Lz4 && lz4_layout == :frame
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

function encode_Lz4_block(input::AbstractVector{UInt8}; chunk_size::Int = 1024 * 1024 * 8)
    out = UInt8[]
    offset = 1
    while offset <= length(input)
        chunk_end = min(offset + chunk_size - 1, length(input))
        chunk = @view input[offset:chunk_end]

        # Compress the raw chunk with LZ4 block codec
        # LZ4BlockEncodeOptions does NOT prepend the uncompressed size,
        # so we must prepend the LE uint32 ourselves to match Python's
        # lz4.block.compress(store_size=True) behaviour.
        compressed_payload = encode(LZ4BlockEncodeOptions(), chunk)
        uncompressed_size = UInt32(length(chunk))
        compressed_chunk_size = UInt32(4 + length(compressed_payload))  # LE prefix + raw payload

        # Outer ASDF envelope: big-endian compressed chunk size (includes the 4-byte LE prefix)
        append!(out, native2big_U32(compressed_chunk_size))

        # Inner lz4.block store_size=True prefix: little-endian uncompressed size
        append!(
            out, [
                (uncompressed_size >>> 0x00) & 0xff,
                (uncompressed_size >>> 0x08) & 0xff,
                (uncompressed_size >>> 0x10) & 0xff,
                (uncompressed_size >>> 0x18) & 0xff,
            ]
        )

        # Raw LZ4 block payload
        append!(out, compressed_payload)
        offset = chunk_end + 1
    end

    return out
end
