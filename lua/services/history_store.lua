-- Encrypted, two-tier message-history store.
--
-- Each store (one for DMs, one per saved channel) is a JSON document
-- { v = 1, gen = N, lists = { [key] = {msg...} }, extra = {...} } sealed
-- with ez.identity.history_seal (format EZH1, see CLAUDE.md "Message
-- history"). The key is derived from the identity private key inside C++,
-- so nothing here can decrypt while the identity is passphrase-locked.
--
-- Tiers:
--   flash  /fs/hist/<file>.ezh      always written, lists cut to flash_cap
--   SD     /sd/ezos/hist/<file>.ezh written while a card is mounted, full
-- On load the two are combined by util/history_merge (the newer flash
-- window is joined onto the longer SD archive). The first save after a
-- card appears merges the SD archive in before overwriting it, so
-- booting without the card never shrinks the archive on it.

local hm = require("util.history_merge")

local M = {}

M.FLASH_DIR = "/fs/hist"
M.SD_DIR    = "/sd/ezos/hist"
M.EXT       = ".ezh"

local gens = {}       -- [name] = last gen written or loaded
local loaded = {}     -- [name] = true once load() succeeded (or found nothing)
local sd_synced = {}  -- [name] = true once the SD copy was read or written this mount
-- [name] = { flash = err?, sd = err? }: a tier that exists but could not
-- be read or opened. Saves never write a broken tier, so a transient
-- read error or a file over the read cap cannot be replaced by the
-- shorter in-RAM view. Cleared by clear()/remove() or a clean reload.
local broken = {}
local notified = {}   -- [name|tier] = true once the user was told (reset by load)

-- Record an unreadable tier, log it and tell the user once per tier.
local function mark_broken(name, tier, err)
    broken[name] = broken[name] or {}
    broken[name][tier] = err
    local key = name .. "|" .. tier
    if notified[key] then return end
    notified[key] = true
    ez.log("[History] " .. name .. " " .. tier .. " unreadable (" .. tostring(err)
        .. "); kept read-only")
    if ez.bus and ez.bus.post then
        ez.bus.post("history/degraded", { name = name, tier = tier, error = err })
    end
    local ok, notif = pcall(require, "services.notifications")
    if ok and notif and notif.post then
        pcall(notif.post, {
            title = "History read error",
            body = (tier == "sd" and "SD" or "Flash") .. " copy of " .. name
                .. " could not be read; it will not be overwritten",
            source = "system",
        })
    end
end

--- True when the history key can be derived (identity unlocked).
--- @function available()
function M.available()
    return ez.identity and ez.identity.history_available
        and ez.identity.history_available() or false
end

local function sd_ok()
    return ez.storage.is_sd_available and ez.storage.is_sd_available() or false
end

--- File name for a store name. LittleFS caps names at 31 bytes, so
--- channel names are sanitized, cut, and suffixed with a short hash that
--- keeps different channels apart.
--- @function file_name(name)
function M.file_name(name)
    if name == "dm" then return "dm" .. M.EXT end
    local ch = name:match("^ch/(.*)$") or name
    local safe = ch:gsub("[^%w]", "_"):sub(1, 12)
    local h = ez.crypto.bytes_to_hex(ez.crypto.sha256(name)):sub(1, 8)
    return "ch_" .. safe .. "_" .. h .. M.EXT
end

--- Flash and SD paths of a store.
--- @function paths(name)
function M.paths(name)
    local f = M.file_name(name)
    return M.FLASH_DIR .. "/" .. f, M.SD_DIR .. "/" .. f
end

local function mkdirs(path)
    local acc = ""
    for part in path:gmatch("[^/]+") do
        acc = acc .. "/" .. part
        if acc ~= "/fs" and acc ~= "/sd" and not ez.storage.exists(acc) then
            ez.storage.mkdir(acc)
        end
    end
end

-- Read and open one tier. Falls back to the .tmp copy left by a power
-- cut between remove and rename. Returns decoded table, nil + err when
-- the file exists but cannot be read, opened or decoded, or nil when it
-- does not exist. Missing and unreadable must stay distinct: callers
-- overwrite a missing tier but never an unreadable one.
local function read_tier(name, path)
    local p = path
    if not ez.storage.exists(p) then
        p = path .. ".tmp"
        if not ez.storage.exists(p) then return nil end
    end
    local blob, rerr = ez.storage.read_file(p)
    if not blob then return nil, "read: " .. tostring(rerr or "failed") end
    if #blob == 0 then
        -- A zero-byte file is what an interrupted create leaves; only
        -- treat it as empty when the size agrees.
        local sz = ez.storage.file_size and ez.storage.file_size(p)
        if sz and sz > 0 then return nil, "short read" end
        return nil
    end
    local sz = ez.storage.file_size and ez.storage.file_size(p)
    if sz and sz ~= #blob then return nil, "short read" end
    local json, err = ez.identity.history_open(name, blob)
    if not json then return nil, err end
    local data = ez.storage.json_decode(json)
    if type(data) ~= "table" or type(data.lists) ~= "table" then
        return nil, "bad json"
    end
    return data
end

-- Write via <path>.tmp so a failed write keeps the previous file.
local function write_tier(path, blob)
    mkdirs(path:match("^(.*)/[^/]+$"))
    return require("util.atomic_file").write(path, blob)
end

--- Load a store. Returns { lists, extra } (empty when nothing saved),
--- or nil + "locked" while the history key is unavailable.
--- @function load(name)
function M.load(name)
    if not M.available() then return nil, "locked" end
    local fpath, spath = M.paths(name)
    broken[name] = nil
    notified[name .. "|flash"], notified[name .. "|sd"] = nil, nil
    local flash, ferr = read_tier(name, fpath)
    if ferr then mark_broken(name, "flash", ferr) end
    local sd, serr
    if sd_ok() then
        sd, serr = read_tier(name, spath)
        if serr then
            mark_broken(name, "sd", serr)
        else
            sd_synced[name] = true
        end
    end
    local data = hm.combine(flash, sd)
    loaded[name] = true
    gens[name] = data and data.gen or 0
    if not data then return { lists = {}, extra = nil } end
    return { lists = data.lists or {}, extra = data.extra }
end

--- True once load() ran for the store; saves are refused before.
--- @function is_loaded(name)
function M.is_loaded(name) return loaded[name] == true end

--- Unreadable tiers of a store, or nil when both are fine. A broken
--- tier is read-only: save() skips it until clear() or a reload.
--- @function degraded(name)
function M.degraded(name)
    local b = broken[name]
    if b and (b.flash or b.sd) then return { flash = b.flash, sd = b.sd } end
    return nil
end

local function seal(name, gen, lists, extra)
    local json = ez.storage.json_encode({ v = 1, gen = gen, lists = lists, extra = extra })
    if not json then return nil end
    return ez.identity.history_seal(name, json)
end

--- Save a store: flash gets each list cut to flash_cap, SD (when
--- mounted) the full lists. Refuses until load() ran, so a locked boot
--- can never overwrite saved history with an empty set. The first save
--- after a card appears merges the archive on the card into `lists`
--- (in place) before writing it. Returns true when flash was written.
--- @function save(name, lists, extra, flash_cap)
function M.save(name, lists, extra, flash_cap)
    if not loaded[name] or not M.available() then return false end
    local fpath, spath = M.paths(name)
    local have_sd = sd_ok()
    if not have_sd then
        sd_synced[name] = nil
    elseif not sd_synced[name] then
        -- Re-read until it succeeds: a new card, or a read error that
        -- has gone away, clears the read-only mark.
        if broken[name] then broken[name].sd = nil end
        local sd, serr = read_tier(name, spath)
        if serr then mark_broken(name, "sd", serr) end
        if sd and sd.lists then
            for key, recent in pairs(lists) do
                local merged = hm.merge_list(sd.lists[key], recent)
                for i = 1, #merged do recent[i] = merged[i] end
            end
            if (sd.gen or 0) > (gens[name] or 0) then gens[name] = sd.gen end
        end
    end
    local b = broken[name] or {}
    local gen = (gens[name] or 0) + 1
    gens[name] = gen
    local ok = false
    if b.flash then
        ez.log("[History] " .. name .. ": flash copy unreadable, not saved")
    else
        local fblob = seal(name, gen, hm.trim(lists, flash_cap), extra)
        ok = fblob and write_tier(fpath, fblob) or false
        if not ok then ez.log("[History] " .. name .. ": flash write failed") end
    end
    if have_sd and b.sd then
        ez.log("[History] " .. name .. ": SD archive unreadable, not saved")
    elseif have_sd then
        local sblob = seal(name, gen, lists, extra)
        if sblob and write_tier(spath, sblob) then
            sd_synced[name] = true
        else
            ez.log("[History] " .. name .. ": SD write failed")
            sd_synced[name] = nil
        end
    end
    return ok
end

--- Delete both tiers of a store (clear history). Works while locked.
--- @function remove(name)
function M.remove(name)
    local fpath, spath = M.paths(name)
    for _, p in ipairs({ fpath, fpath .. ".tmp", spath, spath .. ".tmp" }) do
        if (p:sub(1, 4) ~= "/sd/" or sd_ok()) and ez.storage.exists(p) then
            ez.storage.remove(p)
        end
    end
    broken[name] = nil
    -- gens[name] is kept: a later save must outrank an SD copy that
    -- could not be deleted because the card was out.
end

--- Clear a store but keep it usable: saves an empty set (so an SD copy
--- left on an absent card loses to the newer flash file) and deletes
--- the SD file when mounted. Returns true when flash was written.
--- @function clear(name)
function M.clear(name)
    if not loaded[name] then return false end
    -- An explicit clear is the user's way out of a degraded store.
    broken[name] = nil
    local ok = M.save(name, {}, nil, 0)
    local _, spath = M.paths(name)
    if sd_ok() and ez.storage.exists(spath) then ez.storage.remove(spath) end
    sd_synced[name] = nil
    return ok
end

--- Bytes used by a store on flash and on SD.
--- @function sizes(name)
function M.sizes(name)
    local fpath, spath = M.paths(name)
    local f = ez.storage.exists(fpath) and (ez.storage.file_size(fpath) or 0) or 0
    local s = 0
    if sd_ok() and ez.storage.exists(spath) then s = ez.storage.file_size(spath) or 0 end
    return f, s
end

--- @bus history/degraded
--- A history tier could not be read and is kept read-only.
--- @payload {name, tier, error}

return M
