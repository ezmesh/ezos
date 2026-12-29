-- motion_policy: pure decision logic for "moving mode".
--
-- Two parts, both free of ez.* calls so tools/tests/motion_policy.lua runs
-- them on the host:
--
--   detector  -- turns a stream of GPS samples into a moving / stationary
--                state with hysteresis.
--   route()   -- decides whether a cached DM return path may be used for
--                the next send, given where and when it was learned.
--
-- Why: a DM return path starts with the repeater that was nearest when the
-- path was learned. After the user travels a few km that repeater can no
-- longer hear us, so DIRECT sends along the cached path fail and only the
-- final retry floods. While moving, old or far-away paths are skipped and
-- the first attempt floods instead; the peer's PATH_RETURN then teaches us
-- a path from the current location.
--
-- Positions are {lat, lon} in decimal degrees; times are milliseconds.
local geo = require("util.geo")

local M = {}

-- Detection thresholds.
M.SPEED_MPS     = 1.5            -- faster than a stroll
M.SPEED_HOLD_MS = 60 * 1000      -- speed must stay above SPEED_MPS this long
M.DISP_M        = 300            -- or this far from the position DISP_WINDOW_MS ago
M.DISP_WINDOW_MS = 120 * 1000
M.STILL_MS      = 180 * 1000     -- below both thresholds this long -> stationary

-- Route thresholds while moving.
M.PATH_MAX_DIST_M = 500
M.PATH_MAX_AGE_MS = 10 * 60 * 1000

-- History older than this is never needed for the displacement check.
local HISTORY_MS = M.DISP_WINDOW_MS + 60 * 1000

--- New detector state.
--- @function new_detector()
function M.new_detector()
    return { moving = false, fast_since = nil, still_since = nil, hist = {} }
end

-- Distance from the oldest kept sample at least DISP_WINDOW_MS old to `pos`.
-- Returns nil until the history covers the window.
local function displacement(st, now, pos)
    local ref
    for _, h in ipairs(st.hist) do
        if now - h.t >= M.DISP_WINDOW_MS then ref = h else break end
    end
    if not ref then return nil end
    return geo.distance(ref, pos)
end

--- Feed one sample into the detector.
--- `s` = { t = ms, valid = bool, lat, lon, speed_mps }. A sample without a
--- valid fix counts as "no evidence of movement", so a device that loses
--- its fix drops back to stationary after STILL_MS.
--- Returns the moving state and whether it changed on this sample.
--- @function update(st, s)
function M.update(st, s)
    local now = s.t
    local fast = false
    if s.valid and s.lat and s.lon then
        local pos = { lat = s.lat, lon = s.lon }
        -- Trim samples that fell out of the window, keeping the newest
        -- one older than DISP_WINDOW_MS as the displacement reference.
        while #st.hist > 0 and now - st.hist[1].t > HISTORY_MS do
            table.remove(st.hist, 1)
        end
        local d = displacement(st, now, pos)
        st.hist[#st.hist + 1] = { t = now, lat = s.lat, lon = s.lon }
        if (s.speed_mps or 0) > M.SPEED_MPS then
            st.fast_since = st.fast_since or now
            if now - st.fast_since >= M.SPEED_HOLD_MS then fast = true end
        else
            st.fast_since = nil
        end
        if d and d > M.DISP_M then fast = true end
        -- Any sample above the speed threshold, even before it has held
        -- for SPEED_HOLD_MS, keeps an already moving device moving.
        if (s.speed_mps or 0) > M.SPEED_MPS and st.moving then fast = true end
    else
        st.fast_since = nil
        st.hist = {}
    end

    local was = st.moving
    if fast then
        st.still_since = nil
        st.moving = true
    else
        st.still_since = st.still_since or now
        if st.moving and now - st.still_since >= M.STILL_MS then
            st.moving = false
        end
    end
    return st.moving, st.moving ~= was
end

--- Effective moving state for a manual mode ("auto" | "on" | "off").
--- @function effective(mode, detected)
function M.effective(mode, detected)
    if mode == "on" then return true end
    if mode == "off" then return false end
    return detected and true or false
end

--- Decide how to route the next packet to a peer.
--- `rp`  = cached return path { learned_at_ms, lat?, lon? } or nil.
--- `ctx` = { moving = bool, now_ms = ms, pos = {lat, lon} or nil }.
--- Returns "direct" or "flood". Stationary: any cached path is used.
--- Moving: only a path learned <= PATH_MAX_AGE_MS ago within
--- PATH_MAX_DIST_M of the current position. Without a current fix or a
--- position stored with the path there is nothing to compare, so it floods.
--- @function route(rp, ctx)
function M.route(rp, ctx)
    if not rp then return "flood" end
    if not ctx.moving then return "direct" end
    local age = (ctx.now_ms or 0) - (rp.learned_at_ms or 0)
    if age < 0 or age > M.PATH_MAX_AGE_MS then return "flood" end
    if not (ctx.pos and rp.lat and rp.lon) then return "flood" end
    if geo.distance(ctx.pos, rp) > M.PATH_MAX_DIST_M then return "flood" end
    return "direct"
end

return M
