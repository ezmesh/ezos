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

--- Return the saved view table for the exact archive path, or nil.
--- @function get_view(path)
function M.get_view(path)
    if type(path) ~= "string" then return nil end
    return read_views(view_key(path))[path]
end

--- Persist view in a hashed NVS bucket keyed by full archive path; return storage success.
--- @function set_view(path, view)
function M.set_view(path, view)
    if type(path) ~= "string" then return false end
    local key = view_key(path)
    -- Store full paths in each bucket so hash collisions retain both views.
    local views = read_views(key)
    views[path] = view
    return ez.storage.set_pref(key, ez.storage.json_encode(views))
end


--- @pref map_v_<hash>
--- Eight hex hash digits; JSON table maps full archive paths to saved views.

--- @pref map_default
--- Default archive path; exported as DEFAULT_KEY for the picker.


--- @field DEFAULT_KEY
--- map_default preference key used by the archive picker.

return M
