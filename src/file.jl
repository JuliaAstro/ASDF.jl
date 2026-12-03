"""
    ASDFFile

The in-memory representation of a loaded ASDF file, combining the parsed YAML metadata tree
with the binary block infrastructure needed to lazily materialize any array data it references.

# Fields

| Field                 | Description |
| :-------------------- | :---------- |
| `filename`            | Path of the file on disk, as passed to [`ASDF.load_file`](@ref). Used for display and diagnostics only: block data is read through `io`, not by reopening this path. |
| `metadata`            | The fully parsed YAML tree. Keys are the top-level YAML keys (usually strings). Values may be any Julia type produced by the YAML constructors, including [`ASDF.NDArray`](@ref), [`ASDF.ChunkedNDArray`](@ref), nested `Dict`s, `Vector`s, and scalars. |
| `lazy_block_headers`  | All binary block headers found in the file, scanned once at load time. Shared by reference with every [`ASDF.NDArray`](@ref) in `metadata`, allowing them to locate and read their backing blocks on demand. |
| `io`                  | The file handle that `load_file` opened, kept open so block data can be read on demand, or `nothing` for an `ASDFFile` built in memory. Released by `close(af)`. |

`metadata` is stored as an `OrderedDict{Any, Any}` so top-level key order is preserved. The
constructor accepts any `AbstractDict` and builds this from its pairs, so a plain `Dict` may
be passed directly (it adopts that `Dict`'s iteration order); an already-ordered mapping
keeps its order.
"""
struct ASDFFile
    filename::AbstractString
    metadata::OrderedDict{Any, Any}
    lazy_block_headers::LazyBlockHeaders
    io::Union{IO, Nothing}
end

ASDFFile(
    filename::AbstractString, metadata::AbstractDict, lazy_block_headers::LazyBlockHeaders,
    io::Union{IO, Nothing} = nothing,
) = ASDFFile(filename, OrderedDict{Any, Any}(metadata), lazy_block_headers, io)

Base.getindex(af::ASDFFile, key) = af.metadata[key]
Base.setindex!(af::ASDFFile, value, key) = (af.metadata[key] = value; af)
Base.keys(af::ASDFFile) = keys(af.metadata)
Base.values(af::ASDFFile) = values(af.metadata)
Base.haskey(af::ASDFFile, key) = haskey(af.metadata, key)
Base.delete!(af::ASDFFile, key) = (delete!(af.metadata, key); af)
Base.close(af::ASDFFile) = isnothing(af.io) ? nothing : close(af.io)

################################################################################
# Software

const software_name = "ASDF.jl"
const software_author = PkgVersion.@Author "Erik Schnetter <schnetter@gmail.com>"
const software_homepage = "https://github.com/JuliaAstro/ASDF.jl"
const software_version = string(PkgVersion.@Version)

"""
    ASDFLibrary

Software provenance metadata, serialized as a `!core/software-1.0.0 YAML` tag.
[`ASDF.write_file`] inserts an entry automatically under the key `"asdf_library"`
if one is not already present, using the package's own name, author, homepage, and version.
"""
struct ASDFLibrary
    name::AbstractString
    author::AbstractString
    homepage::AbstractString
    version::AbstractString
end
