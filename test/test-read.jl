@testset "Read ASDF file" begin
    asdf = load(joinpath("data", "blue_upchan_gain.00000000.asdf"))
    println(YAML.write(asdf.metadata))

    map_tree(output, asdf.metadata)

    buffer = asdf[0]["buffer"][]
    @test eltype(buffer) == Float16
    @test size(buffer) == (256,)
    @test buffer == fill(1, 256)

    dish_index = asdf[0]["dish_index"][]
    @test eltype(dish_index) == Int32
    @test size(dish_index) == (3, 2)
    @test dish_index == [
        -1 -1
        42 53
        43 54
    ]
end

@testset "Close file" begin
    path = joinpath("data", "asdf-1.6.0", "basic.asdf")

    af = load(path)
    @test isopen(af.io)
    close(af)
    @test !isopen(af.io)
    @test_throws "file has been closed" af["data"][]

    @test ASDF.load_file(af -> af["data"][], path) == 0:7
    nd = ASDF.load_file(af -> af["data"], path)
    @test_throws "file has been closed" nd[]

    @test loadstreaming(af -> af["data"][], path) == 0:7
    nd = loadstreaming(af -> af["data"], path)
    @test_throws "file has been closed" nd[]

    io = nothing
    @test_throws "boom" ASDF.load_file(path) do af
        io = af.io
        error("boom")
    end
    @test !isopen(io)

    @test close(ASDF.ASDFFile("", Dict(), ASDF.LazyBlockHeaders())) === nothing
end

@testset "find_first_block" begin
    io = IOBuffer([zeros(UInt8, 10); ASDF.block_magic_token; zeros(UInt8, 50)])
    @test ASDF.find_first_block(io) == Int64(10)
end

@testset "find_first_block with token beyond first 10 MB buffer" begin
    preamble = zeros(UInt8, 10_000_000)
    io = IOBuffer([preamble; ASDF.block_magic_token; zeros(UInt8, 50)])
    @test ASDF.find_first_block(io) == Int64(10_000_000)
end

@testset "helper functions" begin
    @test ASDF.big2native_U8(UInt8[5, 6, 7]) == 0x05
end

@testset "ASDFFile keys" begin
    file_keys_map = Dict(
        "basic.asdf" => ["asdf_library", "history", "data"],
        "unicode_spp.asdf" => ["asdf_library", "history", "datatype<U", "datatype>U"],
        "structured.asdf" => ["asdf_library", "history", "structured"],
        "scalars.asdf" => ["asdf_library", "history", "float", "int", "string"]
    )
    @testset "$fname" for (fname, keyset) in pairs(file_keys_map)
        loadstreaming(joinpath("data", "asdf-1.6.0", fname)) do asdf
            @test collect(keys(asdf)) == keyset
            @test haskey(asdf, first(keyset))
            @test all(asdf[k] === v for (k, v) in pairs(asdf))
        end
    end
    af = ASDF.ASDFFile("", Dict("a" => 1), ASDF.LazyBlockHeaders())
    @test setindex!(af, 2, "b") === af
    @test delete!(af, "a") === af
    @test !haskey(af, "a")
    @test collect(keys(af)) == ["b"]
end
