-- UE4SS hands engine strings (the command line and native paths) to Lua as
-- UTF-8, while os.getenv and Lua's io/os file APIs use the Windows ANSI code
-- page. A profile under a non-ASCII account name therefore never compares equal
-- to %LOCALAPPDATA%, and io.open/os.remove on the UTF-8 bytes address a
-- different directory that does not exist. Everything below the launcher
-- profile is named with ASCII components, so paths are rebuilt from the ANSI
-- environment root and the profile GUID instead of converting encodings.
local FsPath = {}

function FsPath.canonical(path)
    assert(type(path) == 'string' and path ~= '', 'Missing filesystem path')
    return (path:gsub('\\', '/'):gsub('/+$', ''))
end

function FsPath.lower(path)
    return FsPath.canonical(path):lower()
end

-- %LOCALAPPDATA% is already in the encoding the file APIs use.
function FsPath.runs_root()
    local root = assert(os.getenv('LOCALAPPDATA'), 'LOCALAPPDATA is unavailable')
    return FsPath.canonical(root) .. '/PBZRogue/Runs'
end

-- Accept only the launcher's absolute <Runs>/<GUID> profile and return the same
-- directory as an ANSI path. The engine spelling is still validated so another
-- directory cannot pass on its name alone; the caller also proves identity
-- through the native save probe before using the result.
function FsPath.profile(engine_profile)
    local path = FsPath.canonical(engine_profile)
    for segment in path:gmatch('[^/]+') do
        assert(segment ~= '.' and segment ~= '..', 'Tower profile must use a canonical path')
    end
    assert(path:match('^%a:/') or path:match('^//'), 'Tower profile must be an absolute path')
    local name = path:match('/([0-9a-fA-F]+)$')
    assert(name and #name == 32 and path:lower():match('/pbzrogue/runs/[0-9a-f]+$'),
        'Tower profile must be created by the independent launcher')
    return FsPath.runs_root() .. '/' .. name
end

-- The native save backend receives the engine spelling and stores its files
-- under the same GUID profile.
function FsPath.native_save_dir(engine_profile)
    return FsPath.profile(engine_profile) .. '/NativeSaveGames'
end

return FsPath
