# All use of YAML.jl internals (`YAML._print`, node constructors) is kept in this file.

################################################################################
# Scalars

# A scalar already rendered to its exact YAML text. Its `_print` emits that text verbatim, unlike a
# `String` (which YAML.jl would quote). We cannot instead override YAML.jl's own `_print(::Float64)`:
# replacing another module's method is rejected during precompilation, and doing it from `__init__`
# breaks downstream incremental compilation. So floats are rewritten to this additive type before
# writing (see `yaml_compliant`).
struct YAMLScalar
    text::String
end
YAML._print(io::IO, val::YAMLScalar, level::Int = 0, ignore_level::Bool = false) = println(io, val.text)

# YAML 1.1 only resolves a float written in exponential form when its exponent carries an explicit
# sign (`6.0e+23`, not `6.0e23`). Julia's `string` omits the `+`, and YAML.jl writes that verbatim,
# so strict parsers (e.g., PyYAML used by the Python impl of `asdf`) read such values back as plain
# *strings*, failing schema validation. Inserting the sign fixes the round-trip while keeping
# Julia's shortest round-trippable digits. (`NaN`/`Inf` keep YAML's `.nan`/`.inf` spellings.)
function yaml_float_string(val::AbstractFloat)
    isfinite(val) || return isnan(val) ? ".NaN" : (val > 0 ? ".inf" : "-.inf")
    return replace(string(val), r"[eE](?=[0-9])" => "e+")
end

# Rewrite inline ndarray data so every float is emitted in YAML-1.1-compliant form. Document
# metadata gets the same treatment from `_convert_tree`. The data nests one list per dimension, the
# first `shape` (last Julia) dimension outermost.
yaml_compliant(val::AbstractFloat) = YAMLScalar(yaml_float_string(val))
yaml_compliant(val::AbstractVector) = map(yaml_compliant, val)
yaml_compliant(val::AbstractArray) = map(yaml_compliant, eachslice(val; dims = ndims(val)))
yaml_compliant(val) = val

const complex_tag = "tag:stsci.edu:asdf/core/complex-1.0.0"

# Read a `!core/complex-1.0.0` value such as `1-1j`, `2.5J`, `-1` or `(1+2i)`: a real part, an
# imaginary part marked by a `j`, `J`, `i` or `I` suffix, or both joined by the imaginary part's sign.
function parse_complex(text::AbstractString)
    s = strip(text)
    if startswith(s, '(') && endswith(s, ')')
        s = strip(s[2:(end - 1)])
    end
    last(s) in "jJiI" || return complex(parse(Float64, s))
    imaginary = chop(s)
    # The imaginary part starts at the last sign that neither opens the value nor follows an exponent.
    bytes = codeunits(imaginary)
    k = findlast(i -> i > 1 && bytes[i] in UInt8.(('+', '-')) && !(bytes[i - 1] in UInt8.(('e', 'E'))), eachindex(bytes))
    k === nothing && return complex(0.0, parse(Float64, imaginary))
    return complex(parse(Float64, SubString(imaginary, 1, prevind(imaginary, k))), parse(Float64, SubString(imaginary, k)))
end

# Write a complex number in the `!core/complex-1.0.0` form, with the `i` suffix its schema recommends.
function complex_string(z::Complex)
    part(x) = isnan(x) ? "nan" : isinf(x) ? (x > 0 ? "inf" : "-inf") : string(x)
    # Convert before taking the sign and magnitude: `abs(typemin(Int64))` overflows and stays negative.
    x, y = Float64(real(z)), Float64(imag(z))
    return string(part(x), signbit(y) ? "-" : "+", part(abs(y)), "i")
end

################################################################################
# Reading

# YAML reads an empty list, such as the `shape: []` of a 0-dimensional array, as a `Vector{Any}`.
int64_list(list) = Int64[x::Integer for x in list::AbstractVector]

function make_construct_yaml_ndarray(block_headers::LazyBlockHeaders)
    # Track which too-old tags we have already warned about so each distinct tag is reported at
    # most once per load (a file may hold many ndarray nodes sharing one non-conformant tag).
    warned_tags = Set{String}()
    function construct_yaml_ndarray(constructor::YAML.Constructor, node::YAML.Node)
        # The whole tag may be the inline data itself, a nested list whose type is inferred.
        mapping = if node isa YAML.SequenceNode
            Dict{Any, Any}("data" => YAML.construct_sequence(constructor, node))
        else
            YAML.construct_mapping(constructor, node)
        end
        source = get(mapping, "source", nothing)::Union{Nothing, Integer}
        data = get(mapping, "data", nothing)::Union{Nothing, AbstractVector}
        shape = get(mapping, "shape", nothing)
        shape = shape isa Nothing ? nothing : int64_list(shape)
        datatype = get(mapping, "datatype", nothing) # No annotation needed, `parse_asdf_datatype` handles dispatch
        byteorder = get(mapping, "byteorder", nothing)::Union{Nothing, AbstractString}
        offset = get(mapping, "offset", nothing)::Union{Nothing, Integer}
        strides = get(mapping, "strides", nothing)
        strides = strides isa Nothing ? nothing : int64_list(strides)
        ndarray = NDArray(block_headers, source, data, shape, datatype, byteorder, offset, strides)
        # The datatype should be representable by the tag's ndarray schema version: `float16` (and
        # `complex32`) were only added in 1.1.0. `min_ndarray_version` is the single source of truth,
        # shared with the writer. A too-old tag is non-conformant, but other implementations (e.g.
        # asdf-cxx) emit it, so we warn and load leniently rather than reject the file.
        required = min_ndarray_version(ndarray.datatype)
        m = match(r"ndarray-(\d+\.\d+\.\d+)$", node.tag)
        if m !== nothing && VersionNumber(m[1]) < required && node.tag ∉ warned_tags
            push!(warned_tags, node.tag)
            @warn "ndarray tag is older than the schema version its datatype requires; loading leniently" tag = node.tag required = "!core/ndarray-$required"
        end
        return ndarray
    end
    return construct_yaml_ndarray
end

function make_construct_yaml_ndarray_chunk(block_headers::LazyBlockHeaders)
    function construct_yaml_ndarray_chunk(constructor::YAML.Constructor, node::YAML.Node)
        mapping = YAML.construct_mapping(constructor, node)
        start = int64_list(mapping["start"])
        ndarray = mapping["ndarray"]::NDArray
        return NDArrayChunk(start, ndarray)
    end
    return construct_yaml_ndarray_chunk
end

function make_construct_yaml_chunked_ndarray(block_headers::LazyBlockHeaders)
    function construct_yaml_chunked_ndarray(constructor::YAML.Constructor, node::YAML.Node)
        mapping = YAML.construct_mapping(constructor, node)
        shape = int64_list(mapping["shape"])
        datatype = mapping["datatype"]
        chunks = mapping["chunks"]::AbstractVector{NDArrayChunk}
        return ChunkedNDArray(shape, datatype, chunks)
    end
    return construct_yaml_chunked_ndarray
end

"""
    yaml_constructors(lazy_block_headers::LazyBlockHeaders; extensions)

The YAML constructors that [`ASDF.load_file`](@ref) reads a tree with: those of YAML.jl, and one for each
ASDF tag that has a Julia representation. The arrays they construct find their blocks through
`lazy_block_headers`. See [`ASDF.load_file`](@ref) for `extensions`.
"""
function yaml_constructors(lazy_block_headers::LazyBlockHeaders; extensions)
    # These core container tags carry no behavior of their own (we just want their mapping
    # contents), but the tag itself is provenance worth keeping, so wrap them in a `TaggedMapping`
    # that round-trips the tag on write.
    tagged_map_constructor = (constructor, node) -> TaggedMapping(
        node.tag, YAML.construct_mapping(OrderedDict{Any, Any}, constructor, node)
    )
    asdf_constructors = copy(YAML.default_yaml_constructors)
    delete!(asdf_constructors, "tag:yaml.org,2002:map")  # Let dicttype= handle plain maps
    asdf_constructors["tag:stsci.edu:asdf/core/asdf-1.1.0"] = tagged_map_constructor
    asdf_constructors["tag:stsci.edu:asdf/core/software-1.0.0"] = tagged_map_constructor
    asdf_constructors["tag:stsci.edu:asdf/core/extension_metadata-1.0.0"] = tagged_map_constructor
    asdf_constructors[complex_tag] = (constructor, node) -> parse_complex(YAML.construct_scalar(constructor, node))

    if extensions
        # Use fallbacks for now. Track which unrecognized tags we have already
        # warned about so each distinct tag is reported at most once per load.
        warned_tags = Set{Any}()
        asdf_constructors[nothing] = (constructor, node) -> begin
            if node.tag ∉ warned_tags
                push!(warned_tags, node.tag)
                @warn "Unrecognized tag encountered while loading; falling back to a generic representation" tag = node.tag
            end
            # Wrap in a `Tagged*` type so the unrecognized tag is retained and round-trips on write.
            if node isa YAML.MappingNode
                return TaggedMapping(node.tag, YAML.construct_mapping(OrderedDict{Any, Any}, constructor, node))
            elseif node isa YAML.SequenceNode
                return TaggedSequence(node.tag, YAML.construct_sequence(constructor, node))
            else
                return TaggedScalar(node.tag, YAML.construct_scalar(constructor, node))
            end
        end
    end

    construct_yaml_ndarray = make_construct_yaml_ndarray(lazy_block_headers)
    construct_yaml_chunked_ndarray = make_construct_yaml_chunked_ndarray(lazy_block_headers)
    construct_yaml_ndarray_chunk = make_construct_yaml_ndarray_chunk(lazy_block_headers)

    asdf_constructors′ = copy(asdf_constructors)
    # One constructor handles every ndarray schema version we accept; the per-datatype minimum
    # is enforced inside it via `min_ndarray_version`.
    for v in (v"1.0.0", v"1.1.0")
        asdf_constructors′["tag:stsci.edu:asdf/core/ndarray-$v"] = construct_yaml_ndarray
    end
    asdf_constructors′["tag:stsci.edu:asdf/core/ndarray-chunk-1.0.0"] = construct_yaml_ndarray_chunk
    asdf_constructors′["tag:stsci.edu:asdf/core/chunked-ndarray-1.0.0"] = construct_yaml_chunked_ndarray
    return asdf_constructors′
end

################################################################################
# Writing

# Render a tag for output. An ASDF file declares `%TAG ! tag:stsci.edu:asdf/`, so tags under that
# namespace are written in the `!core/...` shorthand (matching how the writer emits
# `!core/asdf-1.1.0`, `!core/ndarray-...`, etc.); any other tag uses the verbose `!<uri>` form.
# Both parse back to the same tag.
function shorthand_tag(tag::AbstractString)
    prefix = "tag:stsci.edu:asdf/"
    return startswith(tag, prefix) ? "!" * chopprefix(tag, prefix) : "!<" * tag * ">"
end

# Serialize a tagged node by emitting its tag right before the wrapped value, mirroring how
# `NDArrayWrapper` writes `!core/ndarray-1.1.0`. The YAML writer breaks the line after the key only
# for a *non-empty* block collection, so the tag goes on its own indented line there; for scalars
# and for empty collections (printed inline as `{}`/`[]`) the writer leaves us on the key's line,
# so the tag stays inline. Both forms parse back to a tagged node.
function YAML._print(io::IO, val::Union{TaggedMapping, TaggedSequence}, level::Int = 0, ignore_level::Bool = false)
    return if isempty(val.value)
        print(io, shorthand_tag(val.tag), " ")
        YAML._print(io, val.value, level, ignore_level)
    else
        print(io, YAML._indent(shorthand_tag(val.tag) * "\n", level, ignore_level))
        YAML._print(io, val.value, level)
    end
end
function YAML._print(io::IO, val::TaggedScalar, level::Int = 0, ignore_level::Bool = false)
    print(io, shorthand_tag(val.tag), " ")
    return YAML._print(io, val.value, level, ignore_level)
end

function YAML._print(io::IO, val::NDArray, level::Int = 0, ignore_level::Bool = false)
    # TODO: Get compression from underlying header block?
    return YAML._print(io, NDArrayWrapper(val[]; compression = C_None), level, ignore_level)
end

function YAML._print(io::IO, val::ASDFLibrary, level::Int = 0, ignore_level::Bool = false)
    println(io, "!core/software-1.0.0")
    library = OrderedDict(:name => val.name, :author => val.author, :homepage => val.homepage, :version => val.version)
    return YAML._print(io, library, level, ignore_level)
end

function YAML._print(io::IO, val::NDArrayWrapper, level::Int = 0, ignore_level::Bool = false)
    datatype = infer_asdf_datatype(eltype(val.array))
    shape = collect(Int64, reverse(size(val.array)))
    if val.inline
        ndarray = OrderedDict(
            # Route inline data through the float pass so its elements get YAML-1.1 exponents too.
            # `collect` first: `eachslice` misindexes views of views with `Base.IdentityUnitRange` indices.
            :data => yaml_compliant(collect(val.array)),
            :shape => shape,
            :datatype => asdf_datatype_yaml(datatype), #string(Datatype(eltype(val.array))),
            # :offset => 0::Integer,
            # :strides => ::Vector{Int64},
        )
    else
        source = length(blocks.arrays)
        # `write_file()` has a corresponding `push!()` to `blocks.positions`
        push!(blocks.arrays, val)
        ndarray = OrderedDict(
            :source => source::Integer,
            :shape => shape,
            :datatype => asdf_datatype_yaml(datatype),
            :byteorder => string(host_byteorder::Byteorder),
            # :offset => 0::Integer,
            # :strides => ::Vector{Int64},
        )
    end
    # println(io, YAML._indent("-\n", level), "!core/chunked-ndarray-1.0.0")
    # Always emit ndarray-1.1.0: the file we write declares `#ASDF_STANDARD 1.6.0`, whose ndarray
    # schema is 1.1.0, and 1.1.0 is a superset of 1.0.0 so it represents every datatype we support
    # (`min_ndarray_version` never exceeds it). This keeps `float16` arrays valid and round-trips
    # 1.1.0-tagged arrays unchanged.
    # The tag ends its line, so the mapping always starts on the next one, indented. Passing on
    # `ignore_level` (set for a list item) would put its first key at column 0.
    println(io, "!core/ndarray-1.1.0")
    return YAML._print(io, ndarray, level)
end

function YAML.write(file::ASDFFile)
    return "[ASDF file \"$(file.filename)\"]\n" * YAML.write(file.metadata)
end
