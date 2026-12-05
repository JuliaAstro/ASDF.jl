################################################################################
# Reading

"""
    load_file(filename::AbstractString; extensions = false, validate_checksum = true)
    load_file(f::Function, filename::AbstractString; kwargs...)

Reads an ASDF file from disk. The second form calls `f` on the loaded
[`ASDF.ASDFFile`](@ref), closes the file, and returns the result of `f`.

| Parameter           | Description                                                                                                      |
| :------------------ | :--------------------------------------------------------------------------------------------------------------- |
| `filename`          | Path to the `.asdf` file                                                                                         |
| `extensions`        | When `true`, unknown YAML tags are parsed leniently (as maps, sequences, or scalars) instead of raising an error, and a warning naming each unrecognized tag is emitted (once per distinct tag). The tag is retained (see [`ASDF.TaggedMapping`](@ref)) so the node round-trips unchanged on write. |
| `validate_checksum` | When `true`, each block's MD5 checksum is verified against the stored value                                      |

Block data is located lazily. Block headers are scanned after the YAML is parsed,
and array data (`ndarray`) is read only when [`Base.getindex(ndarray::NDArray)`](@ref)
is called, i.e., `ndarray[]`.

!!! note "File handle lifetime"
    The file handle opened by `load_file` stays open so that block data can be
    read on demand, until `close(af)` is called or the do-block form returns.
    Array data not yet read (`ndarray[]`) cannot be read after that.
    Do not move, truncate, or overwrite the source file while any
    [`ASDF.NDArray`](@ref) from it may still be accessed.

```julia
data = ASDF.load_file("myfile.asdf") do af
    af["field_1"][]
end
```
"""
function load_file(filename::AbstractString; extensions = false, validate_checksum = true)
    lazy_block_headers = LazyBlockHeaders()
    constructors = yaml_constructors(lazy_block_headers; extensions)
    io = open(filename, "r")
    try
        metadata = YAML.load(io, constructors; dicttype = OrderedDict{Any, Any})
        # lazy_block_headers.block_headers = find_all_blocks(io, position(io))
        lazy_block_headers.block_headers = find_all_blocks(io; validate_checksum)
        return ASDFFile(filename, metadata, lazy_block_headers, io)
    catch
        close(io)
        rethrow()
    end
end

function load_file(f::Function, filename::AbstractString; kwargs...)
    af = load_file(filename; kwargs...)
    try
        return f(af)
    finally
        close(af)
    end
end

"""
    load(f::AbstractString)

Load an asdf file at filepath `f`.

## Examples

```jldoctest
julia> using OrderedCollections: OrderedDict

julia> doc = OrderedDict(string("field_", i) => rand(10) for i in 1:5); # Create some sample data

julia> save("myfile.asdf", doc)

julia> load("myfile.asdf")
myfile.asdf
├─ field_1::Vector{Float64} | shape = (10,)
├─ field_2::Vector{Float64} | shape = (10,)
├─ field_3::Vector{Float64} | shape = (10,)
├─ field_4::Vector{Float64} | shape = (10,)
├─ field_5::Vector{Float64} | shape = (10,)
└─ asdf_library::TaggedMapping
   ├─ name::String | ASDF.jl
   ├─ author::String | Erik Schnetter <schnetter@gmail.com>
   ├─ homepage::String | https://github.com/JuliaAstro/ASDF.jl
   └─ version::String | 2.2.0
```
"""
function fileio_load(f::File{format"ASDF"}; kwargs...)
    return load_file(f.filename; kwargs...)
end

@doc (@doc fileio_load) load

"""
    loadstreaming(f::Function, filename::AbstractString)
    loadstreaming(filename::AbstractString)

Like [`load`](@ref), but closes the file when `f` returns, so read any array data
(`ndarray[]`) inside `f`. Without `f`, call `close` on the returned
[`ASDF.ASDFFile`](@ref) when done.

```julia
data = loadstreaming("myfile.asdf") do af
    af["field_1"][]
end
```
"""
fileio_loadstreaming(f::File{format"ASDF"}; kwargs...) = load_file(f.filename; kwargs...)

@doc (@doc fileio_loadstreaming) loadstreaming

################################################################################
# Writing

"""
    Blocks

Module-level accumulator that collects [`ASDF.NDArrayWrapper`](@ref) values and
their corresponding file positions during a single call to [`ASDF.write_file`](@ref).

`Blocks` acts as a two-phase write buffer. In the first phase, as the YAML tree is
serialized, each non-inline [`ASDF.NDArrayWrapper`](@ref) appends itself to `arrays` and
reserves a sequential source index. In the second phase, [`ASDF.write_file`](@ref) iterates
over `arrays`, compresses and writes each block to disk, and records the resulting file
offsets in `positions`. The finalized `positions` vector is then written as the ASDF block
index at the end of the file.

!!! warning "Not thread-safe"
    A single instance of `Blocks` is held in the module-level constant `ASDF.blocks`.
    Because this global state is mutated by [`ASDF.write_file`](@ref), concurrent calls to
    `write_file` from multiple threads will corrupt each other's block lists. Do not call
    `write_file` concurrently.

# Fields

| Field        | Description |
| :----------  | :---------- |
| `arrays`     | Ordered list of arrays to be written as binary blocks, accumulated during YAML serialisation. The position of each wrapper in this vector is its zero-based block source index. |
| `positions`  | Absolute byte offsets of each written block within the output file, populated during the block-writing phase of [`ASDF.write_file`](@ref). `positions[i]` corresponds to `arrays[i]`. |

"""
struct Blocks
    arrays::Vector{NDArrayWrapper}
    positions::Vector{Int64}
    Blocks() = new(NDArrayWrapper[], Int64[])
end

function Base.empty!(blocks::Blocks)
    empty!(blocks.arrays)
    empty!(blocks.positions)
    return nothing
end
Base.isempty(blocks::Blocks) = isempty(blocks.arrays) && isempty(blocks.positions)

# Unfortunately we need a global variable.
# This means that `write_file` is not thread-safe.
const blocks::Blocks = Blocks()

"""
    write_file(filename::AbstractString, document::AbstractDict)

Writes an ASDF file to disk. `document` may contain custom Julia objects with
[`ASDF.to_tree`](@ref) methods, including objects nested inside mappings or
vectors. Values may also include [`NDArrayWrapper`](@ref) instances, which are
serialized as binary blocks with appropriate compression.

Layout of the output file:

1. ASDF/YAML header (`#ASDF 1.0.0, #ASDF_STANDARD 1.6.0, %YAML 1.1`)
1. YAML tree (`!core/asdf-1.1.0`)
1. Binary blocks — one per [`NDArrayWrapper`](@ref) that has `inline == false`
1. Block index (`#ASDF BLOCK INDEX`)
"""
function write_file(filename::AbstractString, document::AbstractDict)
    # Set up block descriptors
    empty!(blocks)

    # Ensure standard tags are present
    # TODO:
    # - [ ] provide a function that generates a standard empty document
    # - [x] don't modify the input
    # - [x] remove the `{Any,Any}` in the test cases
    # - [ ] maybe make the document not a `Dict` but the stuff with the `metadata` that the writer returns?
    # - [ ] preserve insertion order? https://github.com/JuliaAstro/ASDF.jl/tree/ordered
    library = ASDFLibrary(software_name, software_author, software_homepage, software_version)
    # Build the output tree as an `OrderedDict` regardless of the input dict's concrete type, so
    # insertion order is preserved (for a `TaggedMapping` document, `merge` would otherwise fall
    # back to an unordered `Dict` and drop the order). The provenance entry is stamped last.
    full_document = OrderedDict{Any, Any}(document)
    full_document["asdf_library"] = library
    # Convert package-owned objects and normalize floats before block collection.
    full_document = _convert_tree(full_document)

    # Serialize the YAML part before opening the file, so a value that fails to print (such as an array
    # with no ASDF datatype) leaves an existing file intact. Blocks are still written straight to the
    # file, so large arrays are not held in memory twice.
    tree = IOBuffer()
    println(
        tree,
        """#ASDF 1.0.0
        #ASDF_STANDARD 1.6.0
        # This is an ASDF file <https://asdf-standard.readthedocs.io/>
        %YAML 1.1
        %TAG ! tag:stsci.edu:asdf/
        ---
        !core/asdf-1.1.0""",
    )
    YAML.write(tree, full_document)
    println(tree, "...")

    # Write the file. The do-block closes `io` even if writing a block fails,
    # so a leaked stream can't later flush stale bytes over the file.
    open(filename, "w") do io
        write(io, take!(tree))

        # Write blocks
        if !isempty(blocks.arrays)
            for array in blocks.arrays
                push!(blocks.positions, position(io))
                typesize = itemsize(infer_asdf_datatype(eltype(array.array)))
                write_block(io, block_bytes(array), array.compression; array.lz4_layout, typesize)
            end
            # Global `blocks` should have valid state: number of arrays matches number of `positions`.
            # If not, check that `write_file()` and `YAML._print()` match.
            @assert length(blocks.positions) == length(blocks.arrays)

            # Write block list
            write_block_index(io, blocks.positions)
        end
    end

    # Clean up
    empty!(blocks)

    # Done.
    return nothing
end

"""
    save(f::String, data)

Save `data` to an asdf file at filepath `f`.

## Examples

```jldoctest
julia> using OrderedCollections: OrderedDict

julia> data = OrderedDict(string("field_", i) => rand(10) for i in 1:5); # Create some sample data

julia> save("myfile.asdf", data)
```
"""
function fileio_save(f::File{format"ASDF"}, data)
    return write_file(f.filename, data)
end

fileio_save(f::File{format"ASDF"}, af::ASDFFile) = save(f, af.metadata)

@doc (@doc fileio_save) save
