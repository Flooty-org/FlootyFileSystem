module FlootyFileSystem

using Dates
using UUIDs
import FileWatching
import FlootyFileTree

export SKIP_PATTERNS, should_skip, get_file_info, read_directory_tree, read_directory_listing
export FileEvent, WatchHandle, watch_directory, stop_watch, watchers

const SKIP_PATTERNS = Set([".git", ".julia", "node_modules", "__pycache__", ".cache", "target", "build", "dist", ".flooty"])

should_skip(name) = startswith(String(name), ".") || String(name) in SKIP_PATTERNS

function get_file_info(path::AbstractString)
    absolute = normpath(expanduser(String(path)))
    ispath(absolute) || return nothing
    info = stat(absolute)
    modified = Dates.unix2datetime(info.mtime)
    Dict{String,Any}(
        "name" => basename(absolute),
        "type" => isdir(absolute) ? "folder" : "file",
        "size" => isdir(absolute) ? 0 : info.size,
        "mtime" => Dates.format(modified, "yyyy-mm-ddTHH:MM:SSZ"),
        "path" => absolute
    )
end

function read_directory_tree(root::AbstractString; max_depth::Int=4, current_path::AbstractString="")
    absolute = abspath(expanduser(String(root)))
    isdir(absolute) || return Dict{String,Any}("name" => basename(absolute), "type" => "folder", "path" => String(current_path), "children" => [])
    result = Dict{String,Any}(
        "name" => isempty(current_path) ? basename(absolute) : basename(absolute),
        "type" => "folder",
        "path" => String(current_path),
        "children" => Any[],
        "size" => 0
    )
    names = try readdir(absolute) catch; String[]; end
    folders = filter(name -> should_skip(name) == false && isdir(joinpath(absolute, name)), names)
    files = filter(name -> should_skip(name) == false && !isdir(joinpath(absolute, name)) && isfile(joinpath(absolute, name)), names)
    for folder_name in sort(folders; by = lowercase)
        child = read_directory_tree(joinpath(absolute, folder_name); max_depth = max_depth - 1,
                                    current_path = joinpath(current_path, folder_name))
        push!(result["children"], child)
        result["size"] += get(child, "size", 0)
    end
    for file_name in sort(files; by = lowercase)
        info = get_file_info(joinpath(absolute, file_name))
        info !== nothing && push!(result["children"], info)
        result["size"] += get_file_info(joinpath(absolute, file_name))["size"]
    end
    result
end

function read_directory_listing(root::AbstractString; max_entries::Int=512, include_hidden::Bool=false)
    absolute = abspath(expanduser(String(root)))
    isdir(absolute) || return FileTreeEntry[]
    # Use manual walk so hidden files are respected without exposing tree objects to callers.
    tmp = FlootyFileTree.create_tree(absolute; include_hidden = include_hidden, max_depth = 20, id = "tree-" * string(uuid4()))
    entries = try
        FlootyFileTree.list_all_tree(tmp; include_root = false)
    finally
        FlootyFileTree.remove_tree!(tmp)
    end
    return first(entries, min(length(entries), max_entries))
end

const _watchers_lock = ReentrantLock()
const _watchers = Dict{String,Any}()

struct FileEvent
    kind::Symbol
    root::String
    path::String
    at::DateTime
end

mutable struct WatchHandle
    id::String
    root::String
    callback::Any
    stopped::Bool
    lock::ReentrantLock
    tasks::Vector{Task}
    watched::Set{String}
end

Base.display(io::IO, event::FileEvent) = print(io, "FileEvent($(event.kind): $(event.path))")

function _emit!(handie::WatchHandle, kind::Symbol, path::AbstractString)
    event = FileEvent(kind, handie.root, String(path), now(UTC))
    try
        handie.callback(event)
    catch err
        @debug "watching callback failed" exception = (err, catch_backtrace())
    end
    nothing
end

function _snapshot_tree(root::AbstractString; max_depth::Int = 20, max_entries::Int = 2000)
    out = Dict{String,Float64}()
    function walk(path, depth)
        depth > max_depth && return
        entries = try readdir(path; sort = true) catch; String[]; end
        for name in entries
            length(out) >= max_entries && return
            name = String(name)
            should_skip(name) && continue
            full = joinpath(path, name)
            try
                if isdir(full)
                    out[full] = stat(full).mtime
                    walk(full, depth + 1)
                elseif isfile(full)
                    out[full] = stat(full).mtime
                end
            catch
            end
        end
    end
    walk(root, 0)
    out
end

function watch_directory(root::AbstractString; recursive::Bool = true, on_change::Any = (_) -> nothing,
                         include_hidden::Bool = false, max_depth::Int = 4)
    raw = abspath(expanduser(String(root)))
    isdir(raw) || throw(ArgumentError("watch root is not a directory: $raw"))
    id = string(uuid4())
    handle = WatchHandle(id, raw, on_change, false, ReentrantLock(), Task[], Set{String}())
    budget = Ref(2000)
    snapshot = _snapshot_tree(raw; max_depth = max_depth + 2, max_entries = budget[])
    task = Threads.@spawn begin
        current = snapshot
        while !handle.stopped
            sleep(0.5)
            next = _snapshot_tree(raw; max_depth = max_depth + 2, max_entries = budget[])
            for (path, mtime) in next
                if !haskey(current, path)
                    _emit!(handle, :added, path)
                elseif current[path] != mtime
                    _emit!(handle, :changed, path)
                end
            end
            for path in keys(current)
                haskey(next, path) || _emit!(handle, :deleted, path)
            end
            current = next
        end
    end
    push!(handle.tasks, task)
    lock(_watchers_lock) do
        _watchers[id] = handle
    end
    return handle
end

function stop_watch(handle::AbstractString)
    key = String(handle)
    lock(_watchers_lock) do
        found = get(_watchers, key, nothing)
        found === nothing && return false
        found.stopped = true
        for task in found.tasks
            try; schedule(task, InterruptException(); error=false); catch; end
        end
        delete!(_watchers, key)
        return true
    end
end

stop_watch(handle::WatchHandle) = stop_watch(handle.id)
function watchers()
    lock(_watchers_lock) do
        return collect(keys(_watchers))
    end
end

end # module FlootyFileSystem
