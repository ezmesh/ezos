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
    local t = { by_cat = {}, channels = {} }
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
            cache = res
        end)
        running = false
        if not ok then ez.log("[Storage] scan failed: " .. tostring(err)) end
        ez.bus.post("storage/usage", cache)
    end)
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
