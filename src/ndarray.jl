"""
    NDArray

A lazily-materialized N-dimensional array stored in an ASDF file,
either as a binary block or inline within the ASDF file.

`NDArray` is the in-memory representation of an `!core/ndarray-X.Y.Z` YAML node.
It holds the array's shape, type, and layout metadata, but defers reading and
decompressing block data until the array is explicitly materialized by calling
[`Base.getindex(ndarray::NDArray)`](@ref).

# Fields

| Field                 | Description |
| :-------------------- | :---------- |
| `lazy_block_headers`  | Reference to the file's block header list. Used to resolve `source` indices at materialization time. |
| `source`              | Zero-based index of the backing binary block, or `nothing` for inline arrays. |
| `data`                | In-memory array for inline data, or `nothing` for block-backed arrays. |
| `shape`               | Array dimensions in **Python/C (row-major) order** — outermost dimension first. The equivalent Julia shape is `reverse(shape)`. |
| `datatype`            | Element type, as an [`ASDF.Datatype`](@ref) enum value. Convert to a Julia type with `Type(datatype)`. |
| `byteorder`           | Byte order of the stored data (`Byteorder_little` or `Byteorder_big`). |
| `offset`              | Byte offset from the start of the block to the first array element. Non-negative. |
| `strides`             | Byte strides in **Python/C (row-major) order**. Must all be positive and `length(strides) == length(shape)`. |
"""
struct NDArray
    lazy_block_headers::LazyBlockHeaders
    source::Union{Nothing, Int64, AbstractString}
    data::Union{Nothing, AbstractArray}
    shape::Vector{Int64}
    datatype::Union{Datatype, StructuredDatatype, AsciiDatatype, Ucs4Datatype}
    byteorder::Byteorder
    offset::Int64
    strides::Vector{Int64} # stored in ASDF (Python/C) order, not in Julia (Fortran) order
    # mask

    function NDArray(
            lazy_block_headers::LazyBlockHeaders,
            source::Union{Nothing, Int64, AbstractString},
            data::Union{Nothing, AbstractArray},
            shape::Vector{Int64},
            datatype::Union{Datatype, StructuredDatatype, AsciiDatatype, Ucs4Datatype},
            byteorder::Byteorder,
            offset::Int64,
            strides::Vector{Int64},
        )
        if (source === nothing) + (data === nothing) != 1
            throw(ArgumentError("Exactly one of `source` or `data` must be provided."))
        end
        if source !== nothing && source < 0
            throw(ArgumentError("`source` must be >= 0 if provided."))
        end
        if data !== nothing
            if eltype(data) != Type(datatype)
                throw(ArgumentError("`data` must contain elements of type given by `datatype`."))
            end
            if size(data) != Tuple(reverse(shape))
                throw(ArgumentError("`shape` does not correctly describe the shape of `data`."))
            end
        end
        if offset < 0
            throw(ArgumentError("`offset` must be >= 0."))
        end
        if length(shape) != length(strides)
            throw(DimensionMismatch("`shape` and `strides` must have the same length."))
        end
        if any(shape .< 0)
            throw(ArgumentError("`shape` cannot have negative elements."))
        end
        if !all(strides .> 0)
            throw(ArgumentError("`strides` must have only positive elements."))
        end
        return new(lazy_block_headers, source, data, shape, datatype, byteorder, offset, strides)
    end
end

# The shape of nested inline lists, read along their first elements; the constructor checks every level.
function inline_shape(data::AbstractVector)
    shape = Int64[]
    level = data
    while level isa AbstractVector
        push!(shape, length(level))
        isempty(level) && break
        level = first(level)
    end
    return shape
end

# The datatype of inline data given without one, by the ndarray schema's inference rules.
function inline_datatype(elements)
    # At least 1, as in NumPy: all-empty strings would otherwise give zero-byte elements and strides.
    any(x -> x isa AbstractString, elements) && return Ucs4Datatype(max(1, maximum(length ∘ string, elements)))
    any(x -> x isa Complex, elements) && return Datatype_complex128
    any(x -> x isa AbstractFloat, elements) && return Datatype_float64
    any(x -> x isa Integer && !(x isa Bool), elements) && return Datatype_int64
    # NumPy also makes an empty array `float64`.
    return isempty(elements) ? Datatype_float64 : Datatype_bool8
end

# An inline element as a value of the datatype's Julia type. `ascii` and `ucs4` elements are YAML
# strings, stored as their character codes padded with nulls to the datatype's length.
inline_element(T::Type, x) = convert(T, x)
function inline_element(T::Type{<:Tuple{Vararg{Union{UInt8, UInt32}}}}, s::AbstractString)
    n = fieldcount(T)
    codes = [UInt32(c) for c in s]
    length(codes) <= n || throw(ArgumentError("inline string $(repr(s)) is longer than the $n characters of its datatype"))
    eltype(T) === UInt8 && any(>(0x7f), codes) && throw(ArgumentError("inline string $(repr(s)) is not ASCII"))
    return T(ntuple(i -> i <= length(codes) ? codes[i] : 0, n))
end
# Any string makes the whole array a string array, so numbers among the strings become strings too.
inline_element(T::Type{<:Tuple{Vararg{Union{UInt8, UInt32}}}}, x::Real) = inline_element(T, string(x))

function NDArray(
        lazy_block_headers::LazyBlockHeaders,
        source::Union{Nothing, Integer},
        data::Union{Nothing, AbstractArray},
        shape::Union{Nothing, AbstractVector{<:Integer}},
        datatype::Union{Nothing, Datatype, StructuredDatatype, AsciiDatatype, Ucs4Datatype, AbstractString, AbstractVector},
        byteorder::Union{Nothing, Byteorder, AbstractString},
        offset::Union{Nothing, Integer} = 0,
        strides::Union{Nothing, <:AbstractVector{<:Integer}} = nothing,
    )
    if source isa Integer
        source = Int64(source)
    end
    if datatype isa AbstractString || datatype isa AbstractVector
        datatype = parse_asdf_datatype(datatype)
    end
    if data isa AbstractVector
        # Inline data may leave out its `shape` and `datatype`, which are then inferred from it.
        if shape isa Nothing
            shape = inline_shape(data)
        end
        # Convert arrays of arrays into multi-dimensional arrays. The data nests one list per dimension with
        # the first `shape` (last Julia) dimension outermost, so its elements in order are column-major for
        # `reverse(shape)`. Unlike `stack`, flattening also handles empty and higher-dimensional data. Each
        # level must have the length `shape` gives and the leaves must be scalars; flattening alone would
        # accept data nested too shallowly or too deeply. Other arrays are already in Julia order.
        shape_error = ArgumentError("`shape` does not correctly describe the shape of `data`.")
        elements = Any[data]
        for n in shape
            all(item -> item isa AbstractVector && length(item) == n, elements) || throw(shape_error)
            elements = collect(Iterators.flatten(elements))
        end
        any(item -> item isa AbstractVector, elements) && throw(shape_error)
        # `null` marks a masked value, which is not supported yet.
        any(isnothing, elements) && throw(ArgumentError("masked inline values (`null`) are not supported yet"))
        if datatype isa Nothing
            datatype = inline_datatype(elements)
        end
        data = reshape(elements, Tuple(reverse(shape)))
    end
    (shape isa Nothing || datatype isa Nothing) && throw(ArgumentError("an ndarray without inline `data` needs `shape` and `datatype`"))
    if data !== nothing
        # Correct element type
        T = Type(datatype)
        data = T[inline_element(T, x) for x in data]
    end
    if byteorder isa Nothing
        byteorder = host_byteorder
    elseif byteorder isa AbstractString
        byteorder = Byteorder(byteorder)
    end
    if offset isa Nothing
        offset = 0
    end
    if strides isa Nothing
        # Calculate byte strides in C order, treating any zero-length dimension as
        # length 1 within this product only (not in `shape` itself). This matches NumPy's
        # convention for default C-contiguous strides (`PyArray_NewFromDescr`),
        # relied on by the reference Python `asdf` package. Without the clamp, a
        # zero-length dimension collapses the stride of every outer dimension whose
        # product includes it down to zero, which then fails the `strides` positivity
        # check below even though no data is ever read from a zero-size array. Negative
        # entries are left unclamped so the shape negativity check below still reports them
        # with its own clear error message. STScI Roman L2 `.asdf` products contain such
        # zero-shape arrays (e.g. `chisq`, `dumo`) with no explicit `strides` key.
        sz = itemsize(datatype)
        strides = [sz * prod(max.(shape[(i + 1):end], 1)) for i in eachindex(shape)]
    end
    return NDArray(
        lazy_block_headers, source, data, Vector{Int64}(shape), datatype, byteorder, Int64(offset), Vector{Int64}(strides)
    )
end

"""
    Base.getindex(ndarray::NDArray)

Returns the fully materialized array. See [`ASDF.NDArray`](@ref) for definitions.
When block-backed (`source` !== `nothing`), this reads and decompresses the block, applies
offset and strides via a [`StridedViews.StridedView`](https://github.com/QuantumKitHub/StridedViews.jl),
reinterprets bytes to `Type(datatype)`, and byte-swaps if `byteorder != host_byteorder`.
The returned array satisfies:

```julia
size(result) == Tuple(reverse(ndarray.shape))
eltype(result) == ASDF.materialized_eltype(ndarray.datatype)
```

For the `ucs4` and `ascii` string datatypes, [`materialized_eltype`](@ref) is a thin
`AbstractString` view over the characters ([`UCS4String`](@ref) / [`AsciiString`](@ref);
see [`stringify_data`](@ref)). For all other datatypes, `eltype(result) == Type(ndarray.datatype)`
and additionally, when the array has at least one element,
`sizeof(eltype) .* strides(result) == Tuple(reverse(ndarray.strides))`
along every dimension with more than one element.
The exception is a structured datatype whose `NamedTuple` pads its fields for alignment:
the block packs them (see [`itemsize`](@ref)), so the records are read field by field into a
dense array in Julia's own layout. (A dimension of length 1 has no well-defined stride,
there is no pair of adjacent elements to space apart along it, and in a zero-element array
no dimension does, so `reshape`/`reinterpret` are free to report any value there; such
strides are excluded from this check.)
"""
function Base.getindex(ndarray::NDArray)
    if ndarray.data !== nothing
        data = ndarray.data
        if ndarray.byteorder != host_byteorder
            error(
                "ndarray byteorder does not match system byteorder; ",
                "byteorder swapping not yet implemented."
            )
        end
    elseif ndarray.source !== nothing
        block = read_block(ndarray.lazy_block_headers.block_headers[ndarray.source + 1])
        # Handle strides and offset.
        # Do this before imposing the datatype because strides are given in bytes.
        typesize = itemsize(ndarray.datatype)
        # `StridedView` reads `block` with `@inbounds`, so a corrupt or crafted
        # `offset`, `shape`, or `strides` must not address bytes past the end of the block.
        # An empty array reads nothing. `big` keeps huge values from overflowing past the check.
        if all(>(0), ndarray.shape)
            nbytes = big(ndarray.offset) + sum(big.(ndarray.shape .- 1) .* ndarray.strides; init = big(0)) + typesize
            if nbytes > length(block)
                throw(
                    ArgumentError(
                        "ndarray `offset`, `shape`, and `strides` address $nbytes bytes of a $(length(block))-byte block"
                    )
                )
            end
        end
        # View the elements' bytes starting `offset` bytes into the block as values of type `T`: add a
        # leading dimension for the bytes of a `T`, impose `T`, then remove that dimension again.
        dims = Tuple(Int.(reverse(ndarray.shape)))
        strides = Tuple(Int.(reverse(ndarray.strides)))
        view_as(T, offset) = reshape(reinterpret(T, StridedView(block, (sizeof(T), dims...), (1, strides...), Int(offset))), dims)
        NT = Type(ndarray.datatype)
        data = if typesize == sizeof(NT)
            view_as(NT, ndarray.offset)
        else
            # The block packs the fields of a structured record, which Julia pads for alignment, so
            # Read each field at its packed offset and assemble the records.
            fields = (ndarray.datatype::StructuredDatatype).fields
            sizes = [itemsize(f.datatype) for f in fields]
            columns = [view_as(Type(f.datatype), ndarray.offset + o) for (f, o) in zip(fields, cumsum(sizes) .- sizes)]
            assemble_records(NT, columns...)
        end
        # Correct byteorder if necessary.
        # Do this after imposing the datatype since byteorder depends on the datatype.
        data = correct_byteorder(data, ndarray.datatype, ndarray.byteorder)
    else
        # Unreachable branch. Caught in the constructor for `NDArray`. This branch would imply that
        # `ndarray` is in invalid state; neither `source` nor `data` is given.
        @assert false # COV_EXCL_LINE
    end

    # Check array layout
    @assert size(data) == Tuple(reverse(ndarray.shape)) # `data` conforms to specified `ndarray.shape`
    @assert eltype(data) == Type(ndarray.datatype) # `data` matches type specified by `ndarray.datatype`
    # A dimension of length 1 has no meaningful stride (there is no pair of adjacent elements
    # to space apart along it), and in an empty array no dimension does — Julia reports
    # stride 0 along any dimension whose faster-varying dimensions include a zero length.
    # Only compare strides where they are meaningful. Records assembled from padded fields are a dense
    # copy in Julia's layout, so their strides follow that layout rather than the block's.
    computed_strides = sizeof(eltype(data)) .* Base.strides(data)
    expected_strides = Tuple(reverse(ndarray.strides))
    data_shape = size(data)
    if (
            sizeof(eltype(data)) == itemsize(ndarray.datatype) && !isempty(data) &&
                any(data_shape[i] > 1 && computed_strides[i] != expected_strides[i] for i in eachindex(data_shape))
        )
        error("`data` has different stride from `ndarray.strides`")
    end

    # Present `ucs4`/`ascii` data as `UCS4String`/`AsciiString` rather than raw tuples of
    # codepoints. Done after the layout checks above, which rely on the `isbitstype` tuple
    # representation; the views are a zero-copy `reinterpret` sharing those bytes, so this is
    # display/behavior only.
    data = stringify_data(data, ndarray.datatype)

    return data::AbstractArray
end

# A function barrier for records assembled from per-field columns.
# Typed, so an empty array still has eltype `NT` rather than whatever inference finds.
assemble_records(::Type{NT}, columns::Vararg{Any, N}) where {NT, N} = NT[NT(values) for values in zip(columns...)]

"""
    correct_byteorder(data, dt::Union{Datatype, AsciiDatatype, Ucs4Datatype}, byteorder::Byteorder)

Applies any necessary byteswap to the `data` within `ndarray` after it has been
reinterpreted as `Type(dt)`, where `dt = ndarray.datatype`.

`byteorder` is the ndarray-level [`Byteorder`](@ref).
"""
correct_byteorder

function correct_byteorder(data, ::Datatype, byteorder::Byteorder)
    if byteorder != host_byteorder
        map!(bswap, data, data)
    end
    return data
end

function correct_byteorder(data, dt::StructuredDatatype, ::Byteorder)
    needs_swap = any(
        !(f.datatype isa AsciiDatatype) && f.byteorder != host_byteorder
            for f in dt.fields
    )
    if needs_swap
        data = map(data) do elem
            swapped = map(dt.fields, Tuple(elem)) do field, val
                if field.datatype isa AsciiDatatype
                    val  # bytes have no endianness
                elseif field.byteorder != host_byteorder
                    bswap(val)
                else
                    val
                end
            end
            Type(dt)(swapped)
        end
    end
    return data
end

function correct_byteorder(data, ::AsciiDatatype, ::Byteorder)
    return data
end

function correct_byteorder(data, ::Ucs4Datatype, byteorder::Byteorder)
    if byteorder != host_byteorder
        data = map(elem -> map(bswap, elem), data)
    end
    return data
end

"""
    stringify_data(data, datatype) -> AbstractArray

Present a materialized [`Ucs4Datatype`](@ref) array as [`UCS4String`](@ref)s, and an
[`AsciiDatatype`](@ref) array as [`AsciiString`](@ref)s, instead of raw tuples of codepoints.
For any other datatype the data is returned unchanged. The string views are `isbitstype` with
the same layout as the backing tuples, so this is a zero-copy `reinterpret`; only display and
behavior change, and writing is unaffected.
"""
stringify_data(data, datatype) = data
stringify_data(data, dt::Ucs4Datatype) = reinterpret(materialized_eltype(dt), data)
stringify_data(data, dt::AsciiDatatype) = reinterpret(materialized_eltype(dt), data)

################################################################################
# Chunked arrays

"""
    NDArrayChunk

A positioned tile within an [`ASDF.ChunkedNDArray`](@ref), pairing an [`ASDF.NDArray`](@ref)
with a zero-based origin that locates the tile in the parent array's coordinate space.

# Fields

| Field     | Description |
| :-------- | :---------- |
| `start`   | Zero-based origin of the tile in **Python/C (row-major) order**, outermost dimension first. All elements must be non-negative. `length(start)` must equal `length(ndarray.strides)`. |
| `ndarray` | The tile data, including its own shape, datatype, byte order, and backing block reference. |
"""
struct NDArrayChunk
    start::Vector{Int64}
    ndarray::NDArray

    function NDArrayChunk(start::Vector{Int64}, ndarray::NDArray)
        if length(start) != length(ndarray.strides)
            error("`start` and `strides` have a different number of elements")
        end
        if any(start .< 0)
            error("`start` cannot contain negative values")
        end
        return new(start, ndarray)
    end
end

function NDArrayChunk(start::AbstractVector{<:Integer}, ndarray::NDArray)
    return NDArrayChunk(Vector{Int64}(start), ndarray)
end

"""
    ChunkedNDArray

A logical N-dimensional array assembled from a collection of arbitrarily-positioned
[`ASDF.NDArrayChunk`](@ref) tiles, each backed by its own binary block or inline data.

`ChunkedNDArray` is the in-memory representation of a `!core/chunked-ndarray-1.X.Y` YAML
node. It defines the shape and element type of the full logical array, but defers all data
access to the individual chunks. The full array is only allocated and populated when
[`Base.getindex(ndarray::NDArray)`](@ref) is called.

# Fields

| Field      | Description |
| :--------- | :---------- |
| `shape`    | Dimensions of the full logical array in **Python/C (row-major) order**, outermost dimension first. All elements must be non-negative. The equivalent Julia shape is `reverse(shape)`. |
| `datatype` | Element type shared by all chunks. Convert to a Julia type with `Type(datatype)`. |
| `chunks`   | Ordered collection of tiles that together populate the logical array. Tiles are written in iteration order when materializing. Later tiles overwrite earlier ones in any overlapping region. |
"""
struct ChunkedNDArray
    shape::Vector{Int64}
    datatype::Union{Datatype, StructuredDatatype, AsciiDatatype, Ucs4Datatype}
    chunks::AbstractVector{NDArrayChunk}

    function ChunkedNDArray(shape::Vector{Int64}, datatype::Datatype, chunks::Vector{NDArrayChunk})
        if any(shape .< 0)
            error("`shape` cannot contain negative values")
        end
        for chunk in chunks
            if length(chunk.start) != length(shape)
                error("Different number of dimensions specified by `chunks` and `shape`")
            end
            # We allow overlaps and gaps in the chunks
            if !all(chunk.start .<= shape)
                error("`chunk.start` exceeds number of elements in dimension")
            end
            if !all(chunk.start + chunk.ndarray.shape .<= shape)
                error("`chunk` exceeds number of elements as specified by `shape`")
            end
            if chunk.ndarray.datatype != datatype
                error("`datatype` and type of `chunk` cannot be different")
            end
        end
        return new(shape, datatype, chunks)
    end
end

function ChunkedNDArray(
        shape::AbstractVector{<:Integer},
        datatype::Union{Datatype, StructuredDatatype, AsciiDatatype, Ucs4Datatype, AbstractString, AbstractVector},
        chunks::AbstractVector{NDArrayChunk}
    )
    if datatype isa AbstractString || datatype isa AbstractVector
        datatype = Datatype(datatype)
    end
    return ChunkedNDArray(Vector{Int64}(shape), datatype, chunks)
end

"""
    Base.getindex(chunked_ndarray::ChunkedNDArray)

Allocates a dense array of shape `reverse(shape)` and fills it by calling
`chunk.ndarray[]` for each chunk, placing the result at the correct offset.
"""
function Base.getindex(chunked_ndarray::ChunkedNDArray)
    shape = chunked_ndarray.shape
    datatype = materialized_eltype(chunked_ndarray.datatype)
    data = Array{datatype}(undef, reverse(shape)...)
    for chunk in chunked_ndarray.chunks
        start = CartesianIndex(reverse(chunk.start .+ 1)...)
        shape = CartesianIndex(reverse(chunk.start + chunk.ndarray.shape)...)
        data[start:shape] .= chunk.ndarray[]
    end
    return data::AbstractArray
end

################################################################################
# Writing

"""
    NDArrayWrapper

A write-side wrapper around a Julia array that carries compression and layout options.
Used as the value type when building a document dict for [`ASDF.write_file`](@ref).

Parameter     | Default   | Description                                                                                                        |
| :---------- | :-------- | :----------------------------------------------------------------------------------------------------------------- |
`compression` | `C_Bzip2` | Applied compression scheme                                                                                         |
`inline`      | `false`   | Embed data in YAML instead of a binary block. Needs at least one dimension and boolean, integer, or float elements |
`lz4_layout`  | `:block`  | `:block` for Python-compatible chunked LZ4, `:frame` for LZ4 frame format                                          |

!!! note
    If the compressed output is larger than the raw input, the block is stored
    uncompressed regardless of the chosen compression.
"""
struct NDArrayWrapper
    array::AbstractArray
    compression::Compression
    inline::Bool
    lz4_layout::Symbol
end
function NDArrayWrapper(
        array::AbstractArray; compression::Compression = C_Bzip2,
        inline::Bool = false, lz4_layout::Symbol = :block
    )
    return NDArrayWrapper(array, compression, inline, lz4_layout)
end
Base.getindex(val::NDArrayWrapper) = val.array

# The bytes of a vector's elements as stored in a block. Julia pads the fields of a `NamedTuple`
# record for alignment and the block packs them (see `itemsize`), so padded records are packed field
# by field.
block_bytes(array::AbstractVector) = reinterpret(UInt8, array)
function block_bytes(array::AbstractVector{T}) where {T <: NamedTuple}
    dt = infer_asdf_datatype(T)
    itemsize(dt) == sizeof(T) && return reinterpret(UInt8, array)
    bytes = Matrix{UInt8}(undef, itemsize(dt), length(array))
    row = 0
    for (k, field) in enumerate(dt.fields)
        n = itemsize(field.datatype)
        raw_arr = reinterpret(UInt8, fieldtype(T, k)[record[k] for record in array])
        bytes[(row + 1):(row + n), :] = reshape(raw_arr, n, :)
        row += n
    end
    return vec(bytes)
end

function block_bytes(wrapper::NDArrayWrapper)
    input = wrapper.array
    # Make dense (contiguous) if necessary
    input = input isa DenseArray ? input : Array(input)
    # Reshape to 1D
    input = reshape(input, :)
    # Reinterpret as UInt8, packing structured records
    return block_bytes(input)
end
