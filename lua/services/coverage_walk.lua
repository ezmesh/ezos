-- Coverage walk: map where this T-Deck can reach a fixed peer.
--
-- While running, every INTERVAL_MS it sends one signal-test ping to the
-- peer (normally the paired home node), alternating between the two
-- transports of services/signal_test:
--   direct  zero-hop REQ, never relayed: is the peer in radio range here?
--   dm      encrypted TXT_MSG, flooded: does a message get there at all,
--           possibly through repeaters?
-- Each ping becomes one CSV row in /sd/coverage/<start>.csv, written when
-- the reply arrives or the ping times out. The position is the GPS fix at
-- send time; the GPS updates about once a second, so a 20 s interval
-- always has a fresh fix when there is one. Rows keep the fix age so
-- stale positions can be filtered out later.
--
-- CSV columns:
--   time      unix seconds at send (0 when the clock is unset)
--   mode      direct | dm
--   ok        1 = reply received, 0 = timed out
--   lat,lon   decimal degrees, empty without a fix
--   fix_age   ms since the GPS fix, empty without a fix
--   sats      satellites in use
--   rssi,snr,hops            how we heard the reply
--   up_rssi,up_snr,up_hops   how the peer heard the ping (home nodes report
--                            these; empty for T-Deck peers)
--   rtt_ms    send to reply
--
-- The Map screen draws the points of the running or last walk
-- (M.points()) and can open a saved CSV (M.load_csv()).
--
-- Bus: coverage_walk/changed (no payload) after every ping, reply,
-- timeout, start and stop.

local signal_test = require("services.signal_test")

local M = {}

M.DIR = "/sd/coverage"
M.INTERVAL_MS = 20000
local TIMEOUT_MS = { direct = 10000, dm = 45000 }
local MAX_POINTS = 1000
local FIX_MAX_AGE_MS = 10000

local HEADER = "time,mode,ok,lat,lon,fix_age,sats,rssi,snr,hops,up_rssi,up_snr,up_hops,rtt_ms\n"

local state = {
    running = false,
    peer_key = nil,
    peer_name = nil,
    path = nil,
    timer = nil,
    sub = nil,
    next_mode = "direct",
    pending = {},      -- nonce -> { mode, sent_ms, t, lat, lon, fix_age, sats }
    points = {},       -- finished rows with a position, for the map
    stats = nil,
    last = nil,        -- last finished row
    write_error = nil,
}

local function new_stats()
    return { sent = 0, direct_ok = 0, direct_lost = 0, dm_ok = 0, dm_lost = 0 }
end
state.stats = new_stats()

local function changed() ez.bus.post("coverage_walk/changed", {}) end

-- Hold or release the GPS receiver (services/gps power on demand, #327).
-- pcall: host tests run this module without the GPS service.
local function gps_hold(on, tag, opts)
    pcall(function()
        local g = require("services.gps")
        if on then g.acquire(tag, opts) else g.release(tag) end
    end)
end

local function nonce()
    -- Correlation id, not a secret: it only has to be unique within a walk.
    return string.format("%08x", ez.crypto.random_int(0, 0x7FFFFFFF))
end

local function now_unix()
    local t = ez.system.get_time_unix and ez.system.get_time_unix() or 0
    if t < 1577836800 then return 0 end  -- clock unset (before 2020)
    return t
end

--- Current fix, or nil when there is none or it is too old to place a ping.
--- @function fix()
function M.fix()
    local loc = ez.gps and ez.gps.get_location and ez.gps.get_location()
    if not (loc and loc.valid) or (loc.age or 0) > FIX_MAX_AGE_MS then return nil end
    local sats = ez.gps.get_satellites and ez.gps.get_satellites()
    return { lat = loc.lat, lon = loc.lon, age = loc.age, sats = sats and sats.count or nil }
end

local function fmt(v, f)
    if v == nil then return "" end
    return f and string.format(f, v) or tostring(v)
end

local function write_row(row)
    if not state.path then return end
    local line = table.concat({
        fmt(row.t), row.mode, row.ok and "1" or "0",
        fmt(row.lat, "%.6f"), fmt(row.lon, "%.6f"), fmt(row.fix_age), fmt(row.sats),
        fmt(row.rssi, "%.0f"), fmt(row.snr, "%.1f"), fmt(row.hops),
        fmt(row.up_rssi, "%.0f"), fmt(row.up_snr, "%.1f"), fmt(row.up_hops),
        fmt(row.rtt_ms),
    }, ",") .. "\n"
    if not ez.storage.append_file(state.path, line) then
        state.write_error = "could not write " .. state.path
    end
end

local function finish(nonce_key, reply)
    local p = state.pending[nonce_key]
    if not p then return end
    state.pending[nonce_key] = nil
    local row = {
        t = p.t, mode = p.mode, ok = reply ~= nil,
        lat = p.lat, lon = p.lon, fix_age = p.fix_age, sats = p.sats,
    }
    if reply then
        row.rssi, row.snr, row.hops = reply.rssi, reply.snr, reply.hops
        row.up_rssi, row.up_snr, row.up_hops = reply.up_rssi, reply.up_snr, reply.up_hops
        row.rtt_ms = ez.system.millis() - p.sent_ms
    end
    local s = state.stats
    local key = p.mode .. (row.ok and "_ok" or "_lost")
    s[key] = s[key] + 1
    write_row(row)
    state.last = row
    if row.lat then
        state.points[#state.points + 1] = row
        if #state.points > MAX_POINTS then table.remove(state.points, 1) end
    end
    changed()
end

local function on_sample(_, s)
    if not state.running or not s or s.kind ~= "R" then return end
    if s.pub_key_hex and state.peer_key and s.pub_key_hex:upper() ~= state.peer_key:upper() then
        return
    end
    if s.nonce and state.pending[s.nonce] then finish(s.nonce, s) end
end

local function sweep()
    local now = ez.system.millis()
    for n, p in pairs(state.pending) do
        if now - p.sent_ms > TIMEOUT_MS[p.mode] then finish(n, nil) end
    end
end

local function ping()
    sweep()
    -- Pings start at the first fix: without one there is nothing to put
    -- on the map. Once it has had a fix the walk keeps pinging through
    -- short losses (rows then carry no position).
    local f = M.fix()
    if not state.had_fix then
        if not f then changed() return end
        state.had_fix = true
    end
    local mode = state.next_mode
    state.next_mode = (mode == "direct") and "dm" or "direct"
    local n = nonce()
    state.pending[n] = {
        mode = mode, sent_ms = ez.system.millis(), t = now_unix(),
        lat = f and f.lat, lon = f and f.lon, fix_age = f and f.age, sats = f and f.sats,
    }
    state.stats.sent = state.stats.sent + 1
    if mode == "direct" then
        signal_test.ping_direct(state.peer_key, n)
    else
        signal_test.ping_dm(state.peer_key, n)
    end
    changed()
end

--- Start a walk against peer_key. Returns true, or nil and a reason.
--- @function start(peer_key, peer_name)
function M.start(peer_key, peer_name)
    if state.running then return nil, "already running" end
    if not peer_key then return nil, "no peer" end
    ez.storage.mkdir(M.DIR)
    local t = now_unix()
    local name = t > 0 and os.date("!%Y%m%d-%H%M%S", t) or ("boot-" .. ez.system.millis())
    local path = M.DIR .. "/" .. name .. ".csv"
    if not ez.storage.write_file(path, HEADER) then return nil, "could not create " .. path .. " (SD card in?)" end

    state.running = true
    gps_hold(true, "walk")
    state.peer_key, state.peer_name, state.path = peer_key, peer_name, path
    state.pending, state.points, state.last, state.write_error = {}, {}, nil, nil
    state.stats = new_stats()
    state.next_mode = "direct"
    state.had_fix = false
    signal_test.start("coverage_walk")
    state.sub = ez.bus.subscribe("signal_test/sample", on_sample)
    -- A walk lasts as long as the user walks; keep the screen-independent
    -- timer running even while the panel is off.
    state.timer = ez.system.set_interval(M.INTERVAL_MS, ping)
    -- Check every 2 s for the first fix so the first ping is not up to
    -- 20 s late; stops itself once the walk has had a fix.
    state.wait_timer = ez.system.set_interval(2000, function()
        if state.had_fix or not state.running then
            if state.wait_timer then ez.system.cancel_timer(state.wait_timer) state.wait_timer = nil end
            return
        end
        if M.fix() then ping() end
    end)
    ping()
    changed()
    return true
end

--- Stop the recorder, cancel its timer and release its signal-test subscription; keep saved CSV.
--- @function stop()
function M.stop()
    if not state.running then return end
    if state.timer then ez.system.cancel_timer(state.timer) end
    if state.wait_timer then ez.system.cancel_timer(state.wait_timer) state.wait_timer = nil end
    if state.sub then ez.bus.unsubscribe(state.sub) end
    state.timer, state.sub = nil, nil
    -- Pings still in flight count as lost: the walk is over.
    for n in pairs(state.pending) do finish(n, nil) end
    state.running = false
    gps_hold(false, "walk")
    signal_test.stop("coverage_walk")
    if state.peer_key then pcall(signal_test.purge_dm_history, state.peer_key) end
    changed()
end

--- Return whether a recording session is running.
--- @function is_running()
function M.is_running() return state.running end
--- Return the live session statistics table.
--- @function stats()
function M.stats() return state.stats end
--- True while a running walk is still waiting for its first GPS fix.
--- @function waiting_for_fix()
function M.waiting_for_fix() return state.running and not state.had_fix end
--- Return the most recent probe result, or nil before results arrive.
--- @function last()
function M.last() return state.last end
--- Return the current CSV path, or nil before recording begins.
--- @function path()
function M.path() return state.path end
--- Return the current peer public key and display name.
--- @function peer()
function M.peer() return state.peer_key, state.peer_name end
--- Return the last CSV write error, or nil.
--- @function write_error()
function M.write_error() return state.write_error end
--- Return the in-memory location/probe points for the map overlay.
--- @function points()
function M.points() return state.points end

--- Saved walks, newest first: { { name, path, size } }.
--- @function list()
function M.list()
    local out = {}
    for _, e in ipairs(ez.storage.list_dir(M.DIR) or {}) do
        if not e.is_dir and e.name:match("%.csv$") then
            out[#out + 1] = { name = e.name, path = M.DIR .. "/" .. e.name, size = e.size }
        end
    end
    table.sort(out, function(a, b) return a.name > b.name end)
    return out
end

--- Rows with a position from a saved CSV, in the same shape as M.points().
--- @function load_csv(path)
function M.load_csv(path)
    local body = ez.storage.read_file(path)
    if not body then return nil, "could not read " .. path end
    local pts = {}
    for line in body:gmatch("[^\n]+") do
        local f = {}
        for v in (line .. ","):gmatch("([^,]*),") do f[#f + 1] = v end
        local lat, lon = tonumber(f[4]), tonumber(f[5])
        if lat and lon then
            pts[#pts + 1] = {
                mode = f[2], ok = f[3] == "1", lat = lat, lon = lon,
                rssi = tonumber(f[8]), hops = tonumber(f[10]),
            }
            if #pts >= MAX_POINTS then break end
        end
    end
    return pts
end


--- @bus coverage_walk/changed
--- Recorder state or probe results changed.
--- @payload {}; query stats/last/path

return M
