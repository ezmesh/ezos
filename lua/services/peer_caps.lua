-- ezOS peer-capability handshake over MeshCore REQ.
--
-- probe(pub) sends an ezOS CAPS request (type 0xE1, empty body). ezOS
-- firmware (T-Deck and home node) answers with a RESPONSE carrying
--   [proto:1][features:4 LE][version_len:1][version ASCII]
-- (ez.mesh.caps_pack / caps_unpack). Stock MeshCore firmware ignores
-- unknown request types, so silence after the timeout means "not ezOS,
-- or out of reach"; that is cached as a negative entry for NEG_TTL_S and
-- retried after.
--
-- Cache: /fs/peer_caps.txt, one line per peer, newest first, max 64:
--   <pubkey hex:64> <features:8 hex> <checked unix:8 hex> <version>
-- features "ffffffff" marks a negative (no answer) entry.

local mesh_req = require("services.mesh_req")

local M = {}

M.SAVE_PATH = "/fs/peer_caps.txt"
M.FEAT = ez.mesh.EZ_FEAT or { CUSTOM = 1, META = 2, ADMIN = 4, HOME_NODE = 8 }
local NEG = 0xFFFFFFFF
local NEG_TTL_S = 24 * 3600
local MAX_PEERS = 64
local PROBE_TIMEOUT_MS = 25000

local cache = {}       -- [pub_hex] = { features, version, checked, negative }
local in_flight = {}   -- [pub_hex] = { callbacks }
local initialized = false

local function now_s()
    return (ez.system.get_time_unix and ez.system.get_time_unix()) or 0
end

local function save()
    local list = {}
    for k, v in pairs(cache) do list[#list + 1] = { k = k, v = v } end
    table.sort(list, function(a, b) return (a.v.checked or 0) > (b.v.checked or 0) end)
    local lines = {}
    for i = 1, math.min(#list, MAX_PEERS) do
        local e = list[i]
        lines[#lines + 1] = string.format("%s %08x %08x %s", e.k,
            e.v.negative and NEG or e.v.features, (e.v.checked or 0) & 0xFFFFFFFF,
            e.v.version or "")
    end
    require("util.atomic_file").write(M.SAVE_PATH, table.concat(lines, "\n"))
end

local function load()
    local data = require("util.atomic_file").read(M.SAVE_PATH)
    if not data then return end
    for line in data:gmatch("[^\n]+") do
        local k, f, c, v = line:match("^(%x+) (%x+) (%x+) ?(.*)$")
        if k and #k == 64 then
            local feat = tonumber(f, 16)
            cache[k:lower()] = {
                features = feat == NEG and 0 or feat,
                negative = feat == NEG,
                checked = tonumber(c, 16),
                version = v:gsub("[^\32-\126]", "?"),
            }
        end
    end
end

local function own_features()
    local f = M.FEAT
    return f.CUSTOM | f.META
end

--- Cached capability record for a peer: {features, version, checked} for
--- an ezOS peer, nil when unknown or the peer did not answer a probe.
--- @function get(pub_key_hex)
function M.get(pub_key_hex)
    local e = cache[(pub_key_hex or ""):lower()]
    if not e or e.negative then return nil end
    return e
end

--- true / false when the cache knows whether the peer has `feature`
--- (a name from M.FEAT, e.g. "META"); nil when the peer was never probed
--- or the negative entry expired.
--- @function supports(pub_key_hex, feature)
function M.supports(pub_key_hex, feature)
    local e = cache[(pub_key_hex or ""):lower()]
    if not e then return nil end
    if e.negative then
        if now_s() - (e.checked or 0) > NEG_TTL_S then return nil end
        return false
    end
    local bit = M.FEAT[feature]
    return bit ~= nil and (e.features & bit) ~= 0
end

--- Ask a peer for its capabilities. cb(record_or_nil) runs once when the
--- RESPONSE arrives or the probe times out. Concurrent probes of the same
--- peer share one request. Safe to call from the main loop.
--- @function probe(pub_key_hex, cb)
function M.probe(pub_key_hex, cb)
    local key = (pub_key_hex or ""):lower()
    if #key ~= 64 then
        if cb then cb(nil) end
        return false
    end
    local f = in_flight[key]
    if f then
        if cb then f[#f + 1] = cb end
        return true
    end
    f = {}
    if cb then f[1] = cb end
    in_flight[key] = f
    local function finish(rec)
        local cbs = in_flight[key] or {}
        in_flight[key] = nil
        if rec then
            cache[key] = { features = rec.features, version = rec.version, checked = now_s() }
        else
            cache[key] = { features = 0, negative = true, checked = now_s() }
        end
        save()
        ez.bus.post("peer_caps/changed", { pub_key_hex = key, ezos = rec ~= nil })
        for _, c in ipairs(cbs) do pcall(c, rec and cache[key] or nil) end
    end
    spawn(function()
        local ok = mesh_req.request(key, mesh_req.TYPE.CAPS, "", {
            timeout_ms = PROBE_TIMEOUT_MS,
            on_response = function(data)
                finish(ez.mesh.caps_unpack(data))
            end,
            on_timeout = function() finish(nil) end,
        })
        if not ok then
            local cbs = in_flight[key] or {}
            in_flight[key] = nil
            for _, c in ipairs(cbs) do pcall(c, nil) end
        end
    end)
    return true
end

--- Probe in the background when the cache has no usable entry.
--- @function ensure(pub_key_hex)
function M.ensure(pub_key_hex)
    if M.supports(pub_key_hex, "CUSTOM") == nil then M.probe(pub_key_hex) end
end

--- Load the cache and answer CAPS requests with our own record.
--- @function init()
function M.init()
    if initialized then return end
    initialized = true
    load()
    mesh_req.register(mesh_req.TYPE.CAPS, function(from)
        local info = ez.system.get_firmware_info and ez.system.get_firmware_info() or {}
        local ver = tostring(info.version or "")
        -- The exact build is only shared with saved contacts.
        local ok, contacts = pcall(require, "services.contacts")
        local known = ok and contacts.is_contact and from
            and (contacts.is_contact(from) or contacts.is_contact(from:lower())
                 or contacts.is_contact(from:upper()))
        if info.build_sha and known then
            ver = ver .. "+" .. tostring(info.build_sha):sub(1, 7)
        end
        return ez.mesh.caps_pack(own_features(), ver:gsub("[^\32-\126]", "?"))
    end)
end

--- @bus peer_caps/changed
--- A probe finished and the cache entry for the peer was updated.
--- @payload {pub_key_hex, ezos}

return M
