using Test
using FlootyFileSystem

function make_fixture()
    path = mktempdir()
    mkpath(joinpath(path, "src", "deep"))
    write(joinpath(path, "README.md"), "readme")
    write(joinpath(path, "src", "deep", "file.txt"), "content")
    return path
end

@testset "FlootyFileSystem" begin
    root = make_fixture()
    entries = read_directory_listing(root)
    @test any(entry -> entry.name == "README.md", entries)
    @test any(entry -> entry.name == "deep" && entry.is_directory, entries)
    info = get_file_info(joinpath(root, "README.md"))
    @test info["name"] == "README.md"
    @test info["type"] == "file"
    @test should_skip(".git")
    @test should_skip("node_modules")
    @test !should_skip("regular")
    observed = Channel{FlootyFileSystem.FileEvent}(1)
    handle = watch_directory(root; recursive = true, on_change = event -> put!(observed, event))
    sleep(0.2)
    write(joinpath(root, "watched.txt"), "watched")
    sleep(3.0)
    @test isready(observed)
    stop_watch(handle)
    @test isempty(watchers())
    tree = read_directory_tree(root)
    @test tree["type"] == "folder"
    @test !isempty(tree["children"])
end
