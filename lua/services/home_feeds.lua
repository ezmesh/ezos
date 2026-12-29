-- Small internet feeds served by a paired home node (issue #267).
--
-- The home node fetches the data over its own WiFi (weather: Open-Meteo,
-- hourly) and answers `feed <name> [since]` admin requests; see
-- src/home/feeds.h and the record format in src/home/feed_wx.h. This
-- service asks only when a screen wants the data, never on a timer, and
-- always passes the fetch time of its cached copy as `since`, so an
-- unchanged feed comes back as an empty reply. Over the mesh it asks at
-- most once per MESH_MIN_S unless forced, and the whole forecast is one
-- 110-byte reply.
--
-- Cache: /fs/feed_wx.bin holds the last record verbatim, so the view
-- works offline and shows its age.
--
-- Bus: home_feeds/changed (payload: feed name) when a newer copy arrives.

local M = {}

local CACHE = "/fs/feed_wx.bin"
local LAN_MIN_S = 5 * 60
local MESH_MIN_S = 30 * 60
local HDR, HOUR = 14, 4

local wx = nil          -- decoded forecast or nil
local raw = nil         -- record bytes as received
local last_ask = { lan = -1e9, mesh = -1e9 }   -- millis/1000 of the last request
M.busy = false
M.last_error = nil
-- Path of the last answer: "lan" or "mesh" (services/dual_req), nil before any.
M.last_via = nil

--- Decodes a weather record (src/home/feed_wx.h). Returns a table
--- { fetched, start, lat, lon, hours = { {time, temp, code, precip, wind}, ... } }
--- with nil for unknown values, or nil when malformed.
--- @function decode_wx(bytes)
function M.decode_wx(bytes)
    local b = bytes
    if type(b) ~= "string" or #b < HDR or b:byte(1) ~= 1 then return nil end
    local fetched, start, n, lat, lon = string.unpack("<I4I4Bi2i2", b, 2)
    if n > 24 or #b ~= HDR + n * HOUR then return nil end
    local out = { fetched = fetched, start = start, lat = lat / 10, lon = lon / 10, hours = {} }
    for i = 0, n - 1 do
        local t, code, p, w = string.unpack("<i1BBB", b, HDR + 1 + i * HOUR)
        out.hours[i + 1] = {
            time = start + i * 3600,
            temp = t ~= -128 and t or nil,
            code = code ~= 255 and code or nil,
            precip = p ~= 255 and p / 10 or nil,
            wind = w ~= 255 and w or nil,
        }
    end
    return out
end

local function load_cache()
    if raw then return end
    local data = ez.storage.read_file(CACHE)
    local d = M.decode_wx(data)
    if d then raw, wx = data, d end
end

--- Cached forecast (see decode_wx) or nil.
--- @function get_wx()
function M.get_wx()
    load_cache()
    return wx
end

-- WMO weather interpretation codes, short ASCII labels.
local WMO = {
    [0] = "Clear", [1] = "Mostly clear", [2] = "Partly cloudy", [3] = "Overcast",
    [45] = "Fog", [48] = "Rime fog",
    [51] = "Drizzle", [53] = "Drizzle", [55] = "Heavy drizzle",
    [56] = "Icy drizzle", [57] = "Icy drizzle",
    [61] = "Light rain", [63] = "Rain", [65] = "Heavy rain",
    [66] = "Icy rain", [67] = "Icy rain",
    [71] = "Light snow", [73] = "Snow", [75] = "Heavy snow", [77] = "Snow grains",
    [80] = "Showers", [81] = "Showers", [82] = "Heavy showers",
    [85] = "Snow showers", [86] = "Snow showers",
    [95] = "Thunderstorm", [96] = "Thunder, hail", [99] = "Thunder, hail",
}

--- Short label for a WMO weather code.
--- @function wmo_label(code)
function M.wmo_label(code)
    if code == nil then return "?" end
    return WMO[code] or ("Code " .. code)
end

local function now_s() return ez.system.millis() // 1000 end

-- The node to ask: the first paired one (owner or admin).
local function node()
    local ok, hn = pcall(require, "services.home_node")
    if not ok then return nil end
    return hn.get_nodes()[1], hn
end

--- Asks the home node for a newer forecast. cb(ok, msg, via) with msg one
--- of "updated", "unchanged", "skipped" (rate limit) or an error, and via
--- "lan" / "mesh" when the node answered. opts.force skips the rate
--- limit. The request tries the LAN first and falls back to the mesh
--- (services/dual_req); the rate limit follows the path it expects.
--- @function refresh_wx(cb, opts)
function M.refresh_wx(cb, opts)
    cb = cb or function() end
    opts = opts or {}
    load_cache()
    local n, hn = node()
    if not n then cb(false, "No paired home node"); return end
    if M.busy then cb(false, "busy"); return end
    local ok_d, dual = pcall(require, "services.dual_req")
    local via = ok_d and dual.predict({ id = n.pub_hex, ip = n.ip, mesh = n.pub_hex }) or "mesh"
    local min_s = via == "lan" and LAN_MIN_S or MESH_MIN_S
    if not opts.force and now_s() - last_ask[via] < min_s then
        cb(true, "skipped"); return
    end
    last_ask[via] = now_s()
    M.busy = true
    hn.request("feed wx " .. tostring(wx and wx.fetched or 0), function(status, body, rvia)
        M.busy = false
        if status ~= nil then M.last_via = rvia end
        if status ~= hn.ST_OK then
            M.last_error = status == nil and (body or "timeout") or ("node: " .. tostring(body))
            cb(false, M.last_error); return
        end
        M.last_error = nil
        if body == nil or #body == 0 then cb(true, "unchanged", rvia); return end
        local d = M.decode_wx(body)
        if not d then M.last_error = "bad record"; cb(false, M.last_error); return end
        raw, wx = body, d
        ez.storage.write_file(CACHE, body)
        ez.bus.post("home_feeds/changed", "wx")
        cb(true, "updated", rvia)
    end, n)
end

--- Sets the home node's weather location from this device's GPS,
--- rounded to 0.1 degree (about 11 km). Owner only. cb(ok, msg).
--- @function set_location_from_gps(cb)
function M.set_location_from_gps(cb)
    local n, hn = node()
    if not n then cb(false, "No paired home node"); return end
    local loc = ez.gps and ez.gps.get_location()
    if not (loc and loc.valid) then cb(false, "No GPS fix"); return end
    local lat = math.floor(loc.lat * 10 + 0.5) / 10
    local lon = math.floor(loc.lon * 10 + 0.5) / 10
    hn.request(string.format("wx loc %.1f %.1f", lat, lon), function(status, body, rvia)
        if status ~= nil then M.last_via = rvia end
        if status == hn.ST_OK then
            -- The old forecast is for another place; ask again soon.
            last_ask.lan, last_ask.mesh = -1e9, -1e9
            cb(true, body, rvia)
        else
            cb(false, status == nil and (body or "timeout") or tostring(body))
        end
    end, n)
end

--- @bus home_feeds/changed
--- A newer feed copy arrived from the home node.
--- @payload Feed name ("wx")

return M
