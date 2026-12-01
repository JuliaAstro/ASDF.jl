"""
    TaggedMapping{D} <: AbstractDict
    TaggedSequence{V} <: AbstractVector
    TaggedScalar <: AbstractString

A YAML node that carries a `tag` with no dedicated Julia representation, produced by
[`ASDF.load_file`](@ref). This covers two cases: recognized core container tags such as
`!core/software-1.0.0` and `!core/extension_metadata-1.0.0`, which are kept for their provenance
but otherwise behave as plain mappings; and, when loading with `extensions = true`, unrecognized
extension tags that would otherwise raise an error. Each behaves exactly like its wrapped `value`.
A mapping indexes and iterates as a dict, a sequence as a vector, a scalar as a string, while
retaining the original `tag` so the node round-trips unchanged through [`ASDF.write_file`](@ref).
The `tag` field must contain the full tag URI; the writer emits namespace shorthand where applicable.
"""
struct TaggedMapping{D <: AbstractDict} <: AbstractDict{Any, Any}
    tag::String
    value::D
end

@doc (@doc TaggedMapping)
struct TaggedSequence{V <: AbstractVector} <: AbstractVector{Any}
    tag::String
    value::V
end

@doc (@doc TaggedMapping)
struct TaggedScalar <: AbstractString
    tag::String
    value::String
end

# `keys`, `values`, `haskey`, etc. fall back to these via the `AbstractDict` interface.
# `get` is delegated explicitly because the `haskey`/`get` fallbacks need a 3-arg `get`.
Base.getindex(m::TaggedMapping, k) = getindex(m.value, k)
Base.get(m::TaggedMapping, k, default) = get(m.value, k, default)
Base.length(m::TaggedMapping) = length(m.value)
Base.iterate(m::TaggedMapping, state...) = iterate(m.value, state...)
# Mutation is delegated to the wrapped value so a loaded node can be edited in place (e.g.
# `af["asdf_library"]["version"] = "3"`) while retaining the tag; without these, `AbstractDict`
# has no mutating fallbacks and such edits would `MethodError`.
Base.setindex!(m::TaggedMapping, v, k) = (setindex!(m.value, v, k); m)
Base.delete!(m::TaggedMapping, k) = (delete!(m.value, k); m)
Base.empty!(m::TaggedMapping) = (empty!(m.value); m)
Base.get(f::Base.Callable, m::TaggedMapping, k) = get(f, m.value, k)
Base.get!(m::TaggedMapping, k, default) = get!(m.value, k, default)
Base.get!(f::Base.Callable, m::TaggedMapping, k) = get!(f, m.value, k)
Base.pop!(m::TaggedMapping, k) = pop!(m.value, k)
Base.pop!(m::TaggedMapping, k, default) = pop!(m.value, k, default)
# A `TaggedMapping` wraps an `OrderedDict`, so dropping the tag back to one preserves insertion
# order. Define the conversion explicitly to bypass OrderedCollections' generic (and deprecated)
# `AbstractDict`→`OrderedDict` path, which fires when the top-level document tag is stored into
# `ASDFFile.metadata`.
Base.convert(::Type{OrderedDict{Any, Any}}, m::TaggedMapping) = OrderedDict{Any, Any}(m.value)

Base.size(s::TaggedSequence) = size(s.value)
Base.getindex(s::TaggedSequence, i::Int) = getindex(s.value, i)
Base.IndexStyle(::Type{<:TaggedSequence}) = IndexLinear()
# As with `TaggedMapping`, delegate mutation so a loaded sequence stays editable in place. The
# `AbstractArray` `setindex!` fallback errors for a generic wrapped vector, and the resizing methods
# have no fallback at all.
Base.setindex!(s::TaggedSequence, v, i::Int) = (setindex!(s.value, v, i); s)
Base.push!(s::TaggedSequence, items...) = (push!(s.value, items...); s)
Base.pop!(s::TaggedSequence) = pop!(s.value)
Base.insert!(s::TaggedSequence, i::Integer, v) = (insert!(s.value, i, v); s)
Base.deleteat!(s::TaggedSequence, i) = (deleteat!(s.value, i); s)
Base.resize!(s::TaggedSequence, n::Integer) = (resize!(s.value, n); s)
Base.empty!(s::TaggedSequence) = (empty!(s.value); s)

Base.ncodeunits(s::TaggedScalar) = ncodeunits(s.value)
Base.codeunit(s::TaggedScalar) = codeunit(s.value)
Base.codeunit(s::TaggedScalar, i::Integer) = codeunit(s.value, i)
Base.isvalid(s::TaggedScalar, i::Integer) = isvalid(s.value, i)
Base.iterate(s::TaggedScalar, i::Integer = 1) = iterate(s.value, i)
