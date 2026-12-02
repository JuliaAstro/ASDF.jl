struct ASDFTreeNode
    key::Any
    value::Any
end

# Only mappings are walked; vectors (data arrays and lists of containers alike) are leaf nodes,
# summarized by their shape rather than expanded element-by-element.
AbstractTrees.children(n::ASDFTreeNode) =
    n.value isa ASDFFile ? [ASDFTreeNode(k, v) for (k, v) in n.value.metadata] :
    n.value isa AbstractDict ? [ASDFTreeNode(k, v) for (k, v) in n.value] :
    ()

# Compact, module-unqualified type label for a vector node.
vector_typelabel(v::Vector) = "Vector{$(nameof(eltype(v)))}"
vector_typelabel(v::AbstractVector) = string(nameof(typeof(v)))

function AbstractTrees.printnode(io::IO, n::ASDFTreeNode)
    if n.key === nothing
        print(io, basename(n.value.filename))
        return
    end
    val = n.value
    VT = typeof(n.value)
    if val isa AbstractDict
        print(io, n.key, "::", nameof(VT))
    elseif val isa NDArray
        print(
            io, n.key, "::", nameof(VT),
            " | shape = ", val.shape, ", datatype = ", materialized_eltype(val.datatype)
        )
    elseif val isa AbstractVector
        print(io, n.key, "::", vector_typelabel(val), " | shape = ", size(val))
    else
        print(io, n.key, "::", VT, " | ", val)
    end
    return
end

"""
    info(io::IO, af::ASDFFile; max_rows = 20)

Display up to `max_rows` lines of `af` tree. `Base.show` calls this function
internally to display this type. Set `max_rows = Inf` to display all rows.

## Examples

```jldoctest
julia> using OrderedCollections: OrderedDict

julia> doc = OrderedDict(string("field_", i) => rand(10) for i in 1:25);

julia> save("long.asdf", doc)

julia> af = load("long.asdf")
long.asdf
├─ field_1::Vector{Float64} | shape = (10,)
├─ field_2::Vector{Float64} | shape = (10,)
├─ field_3::Vector{Float64} | shape = (10,)
├─ field_4::Vector{Float64} | shape = (10,)
├─ field_5::Vector{Float64} | shape = (10,)
├─ field_6::Vector{Float64} | shape = (10,)
├─ field_7::Vector{Float64} | shape = (10,)
├─ field_8::Vector{Float64} | shape = (10,)
├─ field_9::Vector{Float64} | shape = (10,)
├─ field_10::Vector{Float64} | shape = (10,)
├─ field_11::Vector{Float64} | shape = (10,)
├─ field_12::Vector{Float64} | shape = (10,)
├─ field_13::Vector{Float64} | shape = (10,)
├─ field_14::Vector{Float64} | shape = (10,)
├─ field_15::Vector{Float64} | shape = (10,)
├─ field_16::Vector{Float64} | shape = (10,)
├─ field_17::Vector{Float64} | shape = (10,)
├─ field_18::Vector{Float64} | shape = (10,)
├─ field_19::Vector{Float64} | shape = (10,)
  ⋮  (11) more rows

julia> ASDF.info(af; max_rows = 5)
long.asdf
├─ field_1::Vector{Float64} | shape = (10,)
├─ field_2::Vector{Float64} | shape = (10,)
├─ field_3::Vector{Float64} | shape = (10,)
├─ field_4::Vector{Float64} | shape = (10,)
  ⋮  (26) more rows

julia> ASDF.info(af; max_rows = Inf)
long.asdf
├─ field_1::Vector{Float64} | shape = (10,)
├─ field_2::Vector{Float64} | shape = (10,)
├─ field_3::Vector{Float64} | shape = (10,)
├─ field_4::Vector{Float64} | shape = (10,)
├─ field_5::Vector{Float64} | shape = (10,)
├─ field_6::Vector{Float64} | shape = (10,)
├─ field_7::Vector{Float64} | shape = (10,)
├─ field_8::Vector{Float64} | shape = (10,)
├─ field_9::Vector{Float64} | shape = (10,)
├─ field_10::Vector{Float64} | shape = (10,)
├─ field_11::Vector{Float64} | shape = (10,)
├─ field_12::Vector{Float64} | shape = (10,)
├─ field_13::Vector{Float64} | shape = (10,)
├─ field_14::Vector{Float64} | shape = (10,)
├─ field_15::Vector{Float64} | shape = (10,)
├─ field_16::Vector{Float64} | shape = (10,)
├─ field_17::Vector{Float64} | shape = (10,)
├─ field_18::Vector{Float64} | shape = (10,)
├─ field_19::Vector{Float64} | shape = (10,)
├─ field_20::Vector{Float64} | shape = (10,)
├─ field_21::Vector{Float64} | shape = (10,)
├─ field_22::Vector{Float64} | shape = (10,)
├─ field_23::Vector{Float64} | shape = (10,)
├─ field_24::Vector{Float64} | shape = (10,)
├─ field_25::Vector{Float64} | shape = (10,)
└─ asdf_library::TaggedMapping
   ├─ name::String | ASDF.jl
   ├─ author::String | Erik Schnetter <schnetter@gmail.com>
   ├─ homepage::String | https://github.com/JuliaAstro/ASDF.jl
   └─ version::String | 2.1.2
```
"""
function info(io::IO, af::ASDFFile; max_rows = 20)
    root = ASDFTreeNode(nothing, af)
    # Render the full tree, then count/cut by the *rendered* lines. Counting nodes separately (e.g.
    # via `PostOrderDFS`) overcounts whenever `print_tree` collapses deep subtrees, making the
    # "more rows" tally larger than the number of lines actually withheld.
    buf = IOBuffer()
    AbstractTrees.print_tree(buf, root)
    lines = split(String(take!(buf)), '\n', keepempty = false)

    if length(lines) ≤ max_rows
        foreach(l -> println(io, l), lines)
    else
        foreach(l -> println(io, l), Iterators.take(lines, max_rows))
        println(io, "  ⋮  (", length(lines) - max_rows, ") more rows")
    end
    return
end
info(af; kwargs...) = info(stdout, af; kwargs...)

Base.show(io::IO, ::MIME"text/plain", af::ASDFFile) = info(io, af) # Display up to `max_rows` by default
