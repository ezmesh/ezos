-- Storage usage: walks /fs and /sd in a coroutine (one defer() every few
-- entries so the UI keeps drawing) and sums file sizes per category for
-- Settings > Storage. Results are cached until scan() runs again.

local history_store = require("services.history_store")

local M = {}

M.CATEGORIES = {
    { id = "dm",       label = "DM history" },
    { id = "channels", label = "Channel history" },
    { id = "maps",     label = "Maps" },
    { id = "tracks",   label = "GPS tracks" },
    { id = "packages", label = "Apps (packages)" },
    { id = "logs",     label = "Logs" },
    { id = "nodes",    label = "Node store" },
    { id = "other",    label = "Other" },
}

local YIELD_EVERY = 8
local MAX_DEPTH = 8

local cache = nil      -- last result
local running = false

-- Map a full path to a category id, plus the channel name for
-- channel-history files when it is a joined channel.
local function classify(path, ch_files)
    local fname = path:match("([^/]+)$") or ""
    local base = fname:gsub("%.tmp$", "")
    if path:find("^/fs/hist/") or path:find("^/sd/ezos/hist/") then
        if base == history_store.file_name("dm") then return "dm" end
        return "channels", ch_files[base] or "(left channel)"
    end
    if path == "/fs/dm_history.json" then return "dm" end
    if path:find("^/sd/maps/") then return "maps" end
    if path:find("^/sd/tracks/") then return "tracks" end
    if path:find("^/fs/pkg/") or path:find("^/sd/pkg/") then return "packages" end
    if path:find("^/fs/logs/") then return "logs" end
    if path == "/sd/nodes.bin" or path == "/sd/nodes.bin.tmp" then return "nodes" end
    return "other"
end

local function new_tier()
    local t = { by_cat = {}, channels = {}, dirs = {} }
    for _, c in ipairs(M.CATEGORIES) do t.by_cat[c.id] = 0 end
    return t
end

-- Walk one mount. `tick` yields every YIELD_EVERY entries.
local function walk(root, tier, ch_files, tick)
    local function visit(dir, depth)
        if depth > MAX_DEPTH then return end
        for _, e in ipairs(ez.storage.list_dir(dir) or {}) do
            if not e.is_embedded then
                local p = (dir == root and root or dir) .. "/" .. e.name
                if e.is_dir then
                    visit(p, depth + 1)
                else
                    local cat, ch = classify(p, ch_files)
                    local size = e.size or 0
                    tier.by_cat[cat] = tier.by_cat[cat] + size
                    -- Per top-level directory ("/fs/cache", ...); files in
                    -- the root count under the root itself.
                    local top = p:match("^(" .. root:gsub("%p", "%%%0") .. "/[^/]+)/") or root
                    tier.dirs[top] = (tier.dirs[top] or 0) + size
                    if ch then tier.channels[ch] = (tier.channels[ch] or 0) + size end
                end
                tick()
            end
        end
    end
    visit(root, 0)
end

--- Last scan result or nil: { flash = {total,used,free,by_cat,channels},
--- sd = same or nil, at = millis }.
--- @function get()
function M.get() return cache end

--- True while a scan is in progress.
--- @function is_running()
function M.is_running() return running end

--- Start a background scan (no-op while one runs). Posts
--- storage/usage when done.
--- @function scan()
function M.scan()
    if running then return end
    running = true
    spawn(function()
        local ok, err = pcall(function()
            local ch_files = {}
            local channels = require("services.channels")
            for _, c in ipairs(channels.get_list() or {}) do
                local n = c.name
                ch_files[history_store.file_name(channels.history_store_name(n))] = n
            end
            local n = 0
            local function tick()
                n = n + 1
                if n % YIELD_EVERY == 0 then defer() end
            end
            local res = { at = ez.system.millis() }
            local fi = ez.storage.get_flash_info() or {}
            res.flash = new_tier()
            res.flash.total, res.flash.used, res.flash.free =
                fi.total_bytes or 0, fi.used_bytes or 0, fi.free_bytes or 0
            walk("/fs", res.flash, ch_files, tick)
            if ez.storage.is_sd_available() then
                local si = ez.storage.get_sd_info() or {}
                res.sd = new_tier()
                res.sd.total, res.sd.used, res.sd.free =
                    si.total_bytes or 0, si.used_bytes or 0, si.free_bytes or 0
                walk("/sd", res.sd, ch_files, tick)
            end
            res.mem = M.memory()
            cache = res
        end)
        running = false
        if not ok then ez.log("[Storage] scan failed: " .. tostring(err)) end
        ez.bus.post("storage/usage", cache)
    end)
end

--- Directory holding regenerable data. Nothing in ezOS writes here any
--- more (the Desktop wallpaper cache was removed); kept so old caches
--- can be measured and cleared.
M.CACHE_DIR = "/fs/cache"

--- Delete everything under CACHE_DIR, including the directory itself.
--- Pass yield = true only from a spawn() coroutine: it then defer()s
--- between files. Returns the number of bytes freed.
--- @function clear_cache(yield)
function M.clear_cache(yield)
    if not ez.storage.exists(M.CACHE_DIR) then return 0 end
    local can_yield = yield == true
    local freed = 0
    local function rm(dir, depth)
        for _, e in ipairs(ez.storage.list_dir(dir) or {}) do
            if not e.is_embedded then
                local p = dir .. "/" .. e.name
                if e.is_dir then
                    if depth < MAX_DEPTH then rm(p, depth + 1) end
                    ez.storage.rmdir(p)
                else
                    if ez.storage.remove(p) then freed = freed + (e.size or 0) end
                    if can_yield then defer() end
                end
            end
        end
    end
    rm(M.CACHE_DIR, 0)
    ez.storage.rmdir(M.CACHE_DIR)
    if freed > 0 then
        ez.log("[Storage] Cleared cache: " .. freed .. " bytes")
    end
    return freed
end

--- Memory snapshot from ez.system.get_memory_info() plus the Lua heap
--- (collectgarbage("count"), bytes). Cheap except for the first call
--- after boot, which measures the app image once.
--- @function memory()
function M.memory()
    local m = ez.system.get_memory_info and ez.system.get_memory_info() or {}
    m.lua_heap = math.floor(collectgarbage("count") * 1024)
    return m
end

--- Format "used of total (NN%)" for two byte counts.
--- @function pct(used, total)
function M.pct(used, total)
    if not total or total <= 0 then return "--" end
    return string.format("%d%%", math.floor(used * 100 / total + 0.5))
end

--- Format a byte count as B / KB / MB / GB (ASCII).
--- @function fmt(b)
function M.fmt(b)
    b = b or 0
    if b < 1024 then return string.format("%d B", b) end
    if b < 1024 * 1024 then return string.format("%.1f KB", b / 1024) end
    if b < 1024 * 1024 * 1024 then return string.format("%.1f MB", b / 1048576) end
    return string.format("%.2f GB", b / 1073741824)
end

--- @bus storage/usage
--- A storage scan finished.
--- @payload Result table from get(), or nil when the scan failed

return M
