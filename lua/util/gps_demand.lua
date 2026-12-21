-- util/gps_demand: pure state machine that decides when the GPS receiver
-- should be powered (issue #327). No ez.* calls, so it runs in the host
-- tests (tools/tests/gps_demand.lua); services/gps owns the instance and
-- applies its decisions to the hardware.
--
-- Inputs:
--   mode     "demand" (default), "always" or "off" (master switch off)
--   tier     power tier from services/power: "normal", "frugal", "survival"
--   holds    tag -> { kind, started, dur }. kind is
--              "user"       something the user started (map open, track
--                           recording, live location, a share request)
--              "background" a duty-cycled system need (clock sync, boot
--                           database restore)
--              "sos"        an active SOS; overrides mode, master and tier
--            dur (ms) makes a hold expire on its own, for "power up, try
--            to get a fix, give up" requests.
--
-- Output: tick(now) returns whether the receiver should be on. When the
-- last hold goes away the receiver stays on for a grace period, so hopping
-- between screens doesn't power-cycle it. Survival ignores background
-- holds and "always" (only SOS and user-started needs keep it on).
--
-- Times are millis() values. Every comparison is a difference against a
-- stored start time, so a millis() wrap does not break expiry.

local M = {}

M.GRACE_MS = { normal = 30000, frugal = 10000, survival = 0 }

local Demand = {}
Demand.__index = Demand

--- Create a state machine. The receiver is assumed on (it powers up with
--- the board), so the first tick() with no demand starts the grace period.
--- @function new(opts)
function M.new(opts)
    opts = opts or {}
    return setmetatable({
        mode = opts.mode or "demand",
        tier = opts.tier or "normal",
        holds = {},
        powered = opts.powered ~= false,
        grace_start = nil,
    }, Demand)
end

--- Set the mode: "demand", "always" or "off" (anything else means demand).
--- @function Demand:set_mode(mode)
function Demand:set_mode(mode)
    if mode ~= "demand" and mode ~= "always" and mode ~= "off" then mode = "demand" end
    self.mode = mode
end

--- Set the power tier: "normal", "frugal" or "survival".
--- @function Demand:set_tier(tier)
function Demand:set_tier(tier)
    if M.GRACE_MS[tier] == nil then tier = "normal" end
    self.tier = tier
end

--- Add or refresh a hold. opts.kind defaults to "user"; opts.timeout_ms
--- makes it expire on its own. Re-acquiring a tag replaces its hold.
--- @function Demand:acquire(tag, now, opts)
function Demand:acquire(tag, now, opts)
    opts = opts or {}
    local kind = opts.kind or "user"
    if kind ~= "user" and kind ~= "background" and kind ~= "sos" then kind = "user" end
    self.holds[tag] = { kind = kind, started = now, dur = opts.timeout_ms }
end

--- Drop the hold for tag (no-op when not held).
--- @function Demand:release(tag)
function Demand:release(tag)
    self.holds[tag] = nil
end

--- Whether tag currently holds the receiver.
--- @function Demand:holding(tag)
function Demand:holding(tag)
    return self.holds[tag] ~= nil
end

local function expire(self, now)
    for tag, h in pairs(self.holds) do
        if h.dur and now - h.started >= h.dur then self.holds[tag] = nil end
    end
end

--- Whether anything currently needs the receiver, ignoring the grace
--- period. Second return: the reason ("sos", "always", "hold" or nil).
--- @function Demand:wanted(now)
function Demand:wanted(now)
    expire(self, now)
    for _, h in pairs(self.holds) do
        if h.kind == "sos" then return true, "sos" end
    end
    if self.mode == "off" then return false end
    local survival = self.tier == "survival"
    if self.mode == "always" and not survival then return true, "always" end
    for _, h in pairs(self.holds) do
        if h.kind == "user" or not survival then return true, "hold" end
    end
    return false
end

--- Advance the machine. Returns (powered, changed).
--- @function Demand:tick(now)
function Demand:tick(now)
    local want = self:wanted(now)
    if want then
        self.grace_start = nil
        if not self.powered then
            self.powered = true
            return true, true
        end
        return true, false
    end
    if not self.powered then return false, false end
    -- Master off powers down at once; the user asked for it.
    local grace = self.mode == "off" and 0 or M.GRACE_MS[self.tier]
    self.grace_start = self.grace_start or now
    if now - self.grace_start >= grace then
        self.powered = false
        self.grace_start = nil
        return false, true
    end
    return true, false
end

--- "off", "on" or "grace" (on, but about to power down).
--- @function Demand:state()
function Demand:state()
    if not self.powered then return "off" end
    return self.grace_start and "grace" or "on"
end

--- Sorted list of held tags, for diagnostics.
--- @function Demand:tags()
function Demand:tags()
    local out = {}
    for tag, h in pairs(self.holds) do out[#out + 1] = tag .. ":" .. h.kind end
    table.sort(out)
    return out
end

return M
