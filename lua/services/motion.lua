-- motion: "moving mode" state for routing decisions.
--
-- Samples the GPS every POLL_MS while the receiver is already on and feeds
-- util/motion_policy's detector. This service never powers the GPS up by
-- itself: without a fix the automatic state is "not moving".
--
-- Pref `move_mode` (Settings > Radio): "auto" (default, GPS-detected),
-- "on" (always moving), "off" (never moving).
--
-- Bus: `motion/changed` { moving = bool } on every change of the
-- effective state (detector or pref).
--
-- direct_messages asks `motion.route_context()` before using a cached
-- return path; see util/motion_policy.route().
local policy = require("util.motion_policy")

local M = {}

M.PREF = "move_mode"
M.MODES = { "auto", "on", "off" }

local POLL_MS = 10000

local det = policy.new_detector()
local _effective = false
local _started = false

local function gps_svc()
    local ok, g = pcall(require, "services.gps")
    return ok and g or nil
end

--- Current manual mode: "auto", "on" or "off".
--- @function mode()
function M.mode()
    local v = ez.storage.get_pref(M.PREF, "auto")
    if v == "on" or v == "off" then return v end
    return "auto"
end

local function publish()
    local now = policy.effective(M.mode(), det.moving)
    if now ~= _effective then
        _effective = now
        ez.log("[motion] " .. (now and "moving" or "stationary"))
        ez.bus.post("motion/changed", { moving = now })
    end
end

--- Persist the manual mode and re-evaluate.
--- @function set_mode(m)
function M.set_mode(m)
    if m ~= "on" and m ~= "off" then m = "auto" end
    ez.storage.set_pref(M.PREF, m)
    publish()
end

--- True while moving mode is in effect (manual or detected).
--- @function is_moving()
function M.is_moving()
    return _effective
end

--- Current GPS position if the receiver is on and has a valid fix,
--- as {lat, lon}; nil otherwise.
--- @function position()
function M.position()
    local g = gps_svc()
    local loc = g and g.get_location()
    if loc and loc.valid and loc.lat and loc.lon then
        return { lat = loc.lat, lon = loc.lon }
    end
    return nil
end

--- Context table for util/motion_policy.route().
--- @function route_context()
function M.route_context()
    return { moving = _effective, now_ms = ez.system.millis(),
             pos = _effective and M.position() or nil }
end

--- Status-bar tag: "MV" while moving, "" otherwise.
--- @function short_indicator()
function M.short_indicator()
    return _effective and "MV" or ""
end

local function sample()
    local g = gps_svc()
    local loc = g and g.get_location()   -- nil when GPS disabled; never powers on
    local s = { t = ez.system.millis(), valid = false }
    if loc and loc.valid and loc.lat and loc.lon then
        s.valid, s.lat, s.lon = true, loc.lat, loc.lon
        local mv = ez.gps.get_movement and ez.gps.get_movement()
        if mv and mv.valid and mv.speed then s.speed_mps = mv.speed / 3.6 end
    end
    policy.update(det, s)
    publish()
end

--- Start the sampler. Safe to call more than once.
--- @function start()
function M.start()
    if _started then return end
    _started = true
    publish()
    ez.system.set_interval(POLL_MS, sample)
end

-- Exposed for host tests and diagnostics.
M._detector = function() return det end

return M
