--- Kinetic (momentum) scrolling physics, pure Lua with no device calls.
---
--- A tracker collects drag samples while the finger is down; on lift,
--- `release()` turns the samples of the last WINDOW_MS into a velocity
--- (px/ms). A fling then advances with exponential friction,
--- v(t) = v0 * exp(-t / TAU_MS), integrated per step so the distance
--- travelled depends on elapsed time, not on the frame rate.
--- Positive offset/velocity follows the scroll offset (content moves up).

local M = {}

--- Only samples this recent count towards the release velocity, so a
--- pause before lifting the finger gives no fling.
M.WINDOW_MS = 90
--- Friction time constant: velocity falls to 1/e after this many ms.
M.TAU_MS = 300
--- Release speeds below this (px/ms) do not start a fling.
M.MIN_START_V = 0.25
--- A fling ends when its speed drops below this (px/ms).
M.MIN_V = 0.02
--- Upper bound on the release speed (px/ms), against panel glitches.
M.MAX_V = 4.0
--- Longest step one advance() may integrate, so a stalled frame does
--- not jump the content a long way at once.
M.MAX_DT_MS = 100

local MAX_SAMPLES = 8

--- New sample tracker.
--- @function tracker()
function M.tracker()
    return { n = 0, t = {}, p = {} }
end

--- Record the scroll position `pos` at time `ms`. Keeps the newest
--- MAX_SAMPLES samples.
--- @function add(tr, ms, pos)
function M.add(tr, ms, pos)
    if tr.n == MAX_SAMPLES then
        table.remove(tr.t, 1); table.remove(tr.p, 1)
        tr.n = tr.n - 1
    end
    tr.n = tr.n + 1
    tr.t[tr.n] = ms
    tr.p[tr.n] = pos
end

--- Release velocity in px/ms at lift time `now`, or 0 when there is no
--- fling: fewer than two samples within WINDOW_MS of `now`, or a speed
--- below MIN_START_V. The result is clamped to +-MAX_V.
--- @function release(tr, now)
function M.release(tr, now)
    local first
    for i = 1, tr.n do
        if now - tr.t[i] <= M.WINDOW_MS then first = i; break end
    end
    if not first or first == tr.n then return 0 end
    local dt = tr.t[tr.n] - tr.t[first]
    if dt <= 0 then return 0 end
    local v = (tr.p[tr.n] - tr.p[first]) / dt
    if math.abs(v) < M.MIN_START_V then return 0 end
    if v > M.MAX_V then v = M.MAX_V elseif v < -M.MAX_V then v = -M.MAX_V end
    return v
end

--- Advance a fling by `dt` ms from offset `off` with velocity `v`,
--- clamped to [lo, hi]. Returns the new offset, the new velocity and
--- whether the fling is still running (false once it is slower than
--- MIN_V or has hit a bound, which is a hard stop).
--- @function step(off, v, dt, lo, hi)
function M.step(off, v, dt, lo, hi)
    if dt <= 0 then return off, v, v ~= 0 end
    if dt > M.MAX_DT_MS then dt = M.MAX_DT_MS end
    local decay = math.exp(-dt / M.TAU_MS)
    -- Exact integral of v0 * exp(-t/tau) over [0, dt].
    local new_off = off + v * M.TAU_MS * (1 - decay)
    local new_v = v * decay
    if new_off <= lo then return lo, 0, false end
    if new_off >= hi then return hi, 0, false end
    return new_off, new_v, math.abs(new_v) >= M.MIN_V
end

return M
