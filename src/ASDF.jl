module ASDF

using ChunkCodecLibBlosc: BloscCodec, BloscEncodeOptions
using ChunkCodecLibBzip2: BZ2Codec, BZ2EncodeOptions
using ChunkCodecLibLz4: LZ4BlockCodec, LZ4FrameCodec, LZ4BlockEncodeOptions, LZ4FrameEncodeOptions
using ChunkCodecLibLzma: XZCodec, XZEncodeOptions
using ChunkCodecLibZlib: ZlibCodec, ZlibEncodeOptions
using ChunkCodecLibZstd: ZstdCodec, ZstdEncodeOptions, decode, encode
using MD5: md5
using PkgVersion: PkgVersion
using StridedViews: StridedView
using YAML: YAML
using OrderedCollections: OrderedDict
using FileIO: @format_str, File, load, loadstreaming, save
using AbstractTrees: AbstractTrees
using Dates: Date, DateTime

export load, loadstreaming, save

# Each file defines one concept: its types together with the methods that implement them.
# They are included in dependency order, so a type is always defined before a method dispatches on it.

# Binary layer
include("byteorder.jl")   # `Byteorder`, and integers packed in a fixed byte order
include("compression.jl") # `Compression`, `compress`, `decompress`
include("blocks.jl")      # block headers, reading and writing blocks, the block index

# Data model
include("strings.jl")     # `AsciiString`, `UCS4String`
include("datatypes.jl")   # ASDF datatypes and the Julia types they correspond to
include("ndarray.jl")     # `NDArray`, `ChunkedNDArray`, `NDArrayWrapper`
include("tagged.jl")      # `TaggedMapping`, `TaggedSequence`, `TaggedScalar`
include("file.jl")        # `ASDFFile`, `ASDFLibrary`

# Serialization
include("yaml.jl")        # YAML constructors (reading) and printers (writing) for the data model
include("tree.jl")        # `to_tree`, and converting a document to nodes the YAML writer can print
include("io.jl")          # `load_file`, `write_file`, and the FileIO `load` and `save`

include("show.jl")        # `info` and `show`

end
