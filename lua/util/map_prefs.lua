-- Keep archive preferences within NVS's 15-byte key limit.
local M = { DEFAULT_KEY = "map_default" }

local function view_key(path)
    local hash = 5381
    for i = 1, #path do
        hash = (hash * 33 + path:byte(i)) & 0xffffffff
    end
    return string.format("map_v_%08x", hash)
end

local function read_views(key)
    local raw = ez.storage.get_pref(key, "")
    if raw == "" then return {} end
    local views = ez.storage.json_decode(raw)
    return type(views) == "table" and views or {}
end

function M.get_view(path)
    return read_views(view_key(path))[path]
end

function M.set_view(path, view)
    local key = view_key(path)
    -- Store full paths in each bucket so hash collisions retain both views.
    local views = read_views(key)
    views[path] = view
    return ez.storage.set_pref(key, ez.storage.json_encode(views))
end

return M
