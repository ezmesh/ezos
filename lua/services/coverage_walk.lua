-- Coverage walk: map where this T-Deck can reach a fixed peer.
--
-- While running, every INTERVAL_MS it sends one signal-test ping to the
-- peer (normally the paired home node), alternating between the two
-- transports of services/signal_test:
--   direct  zero-hop REQ, never relayed: is the peer in radio range here?
--   dm      encrypted TXT_MSG, flooded: does a message get there at all,
--           possibly through repeaters?
-- Each ping becomes one CSV row in a services/coverage_log file
-- (/sd/coverage/<start_unix>-<peer>.csv, format in that module), written
-- when the reply arrives or the ping times out. The position is the GPS
-- fix at send time; the GPS updates about once a second, so a 20 s
-- interval always has a fresh fix when there is one.
--
-- The Map screen draws the points of the running or last log
-- (coverage_log.live_points()) and can open a saved CSV.
--
-- Bus: coverage_walk/changed (no payload) after every ping, reply,
-- timeout, start and stop.

local signal_test = require("services.signal_test")

local coverage_log = require("services.coverage_log")

local M = {}

M.DIR = coverage_log.DIR
M.INTERVAL_MS = 20000

local state = {
    running = false,
    peer_key = nil,
    peer_name = nil,
    log = nil,         -- coverage_log session
    timer = nil,
    sub = nil,
    next_mode = "direct",
    stats = nil,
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

--- Current fix, or nil when there is none or it is too old to place a ping.
--- @function fix()
M.fix = coverage_log.fix

local function on_row(row)
    local s = state.stats
    local key = row.mode .. (row.ok and "_ok" or "_lost")
    if s[key] then s[key] = s[key] + 1 end
    changed()
end

local function on_sample(_, s)
    if not state.running or not state.log then return end
    state.log:on_sample(s)
end

local function ping()
    state.log:sweep()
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
    if not state.log:probe(n, mode, f) then changed() return end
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
    local log, err = coverage_log.open(peer_key, peer_name, { on_row = on_row })
    if not log then return nil, err end

    state.running = true
    gps_hold(true, "walk")
    state.peer_key, state.peer_name, state.log = peer_key, peer_name, log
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
    state.log:close()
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
function M.last() return state.log and state.log.last end
--- Return the current CSV path, or nil before recording begins.
--- @function path()
function M.path() return state.log and state.log.path end
--- Return the current peer public key and display name.
--- @function peer()
function M.peer() return state.peer_key, state.peer_name end
--- Return the last CSV write error, or nil.
--- @function write_error()
function M.write_error() return state.log and state.log.write_error end
--- Return the in-memory location/probe points for the map overlay.
--- @function points()
function M.points() return state.log and state.log.points or {} end

--- Saved logs, newest first: { { name, path, size } }.
--- @function list()
M.list = coverage_log.list

--- Rows with a position from a saved CSV, in the same shape as M.points().
--- @function load_csv(path)
M.load_csv = coverage_log.load


--- @bus coverage_walk/changed
--- Recorder state or probe results changed.
--- @payload {}; query stats/last/path

return M
