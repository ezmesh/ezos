-- Host test for lua/util/motion_policy.lua (moving mode): run
-- `lua tools/tests/motion_policy.lua` from the repo root.
package.path = 'lua/?.lua;' .. package.path
local P = require('util.motion_policy')

local MIN = 60 * 1000
-- About 0.0009 deg of latitude = 100 m.
local function north(m) return 52 + m / 111195 end

-- ---- route(): path age / distance / moving -> direct | flood ----
local here = { lat = 52, lon = 5 }
local rp = { learned_at_ms = 0, lat = 52, lon = 5 }
assert(P.route(nil, { moving = false, now_ms = 0 }) == 'flood', 'no path floods')
assert(P.route(rp, { moving = false, now_ms = 100 * MIN }) == 'direct', 'stationary: old path used')
assert(P.route({ learned_at_ms = 0 }, { moving = false, now_ms = 0 }) == 'direct',
    'stationary: path without position used')
assert(P.route(rp, { moving = true, now_ms = 5 * MIN, pos = here }) == 'direct', 'moving: near + fresh')
assert(P.route(rp, { moving = true, now_ms = 10 * MIN, pos = here }) == 'direct', 'moving: age at limit')
assert(P.route(rp, { moving = true, now_ms = 10 * MIN + 1, pos = here }) == 'flood', 'moving: too old')
assert(P.route(rp, { moving = true, now_ms = MIN, pos = { lat = north(450), lon = 5 } }) == 'direct',
    'moving: 450 m')
assert(P.route(rp, { moving = true, now_ms = MIN, pos = { lat = north(600), lon = 5 } }) == 'flood',
    'moving: 600 m')
assert(P.route(rp, { moving = true, now_ms = MIN, pos = nil }) == 'flood', 'moving: no fix')
assert(P.route({ learned_at_ms = 0 }, { moving = true, now_ms = MIN, pos = here }) == 'flood',
    'moving: path learned without fix')
assert(P.route({ learned_at_ms = 5 * MIN, lat = 52, lon = 5 },
    { moving = true, now_ms = MIN, pos = here }) == 'flood', 'moving: millis wrapped / future')

-- ---- effective(): manual override ----
assert(P.effective('on', false) == true)
assert(P.effective('off', true) == false)
assert(P.effective('auto', true) == true)
assert(P.effective('auto', false) == false)
assert(P.effective('bogus', nil) == false)

-- ---- detector ----
local function run(det, from_s, to_s, step_s, f)
    local moving, changed_at
    for t = from_s, to_s, step_s do
        local s = f(t)
        s.t = t * 1000
        local m, ch = P.update(det, s)
        if ch then changed_at = t end
        moving = m
    end
    return moving, changed_at
end

-- Walking 2 m/s: moving after the 60 s hold, not before.
do
    local d = P.new_detector()
    local m, at = run(d, 0, 120, 10, function(t)
        return { valid = true, lat = north(2 * t), lon = 5, speed_mps = 2 }
    end)
    assert(m and at == 60, 'speed hold: changed at ' .. tostring(at))
    -- Short burst of speed (30 s) does not trigger.
    local d2 = P.new_detector()
    local m2 = run(d2, 0, 200, 10, function(t)
        return { valid = true, lat = 52, lon = 5, speed_mps = (t < 30) and 3 or 0 }
    end)
    assert(not m2, 'short burst stays stationary')
    -- Stop: stationary again 180 s after the last fast sample.
    local m3, at3 = run(d, 130, 400, 10, function()
        return { valid = true, lat = north(240), lon = 5, speed_mps = 0 }
    end)
    assert(not m3 and at3 == 310, 'still: changed at ' .. tostring(at3))
end

-- Displacement without a speed reading: 4 m/s with speed 0 reported.
do
    local d = P.new_detector()
    local m, at = run(d, 0, 200, 10, function(t)
        return { valid = true, lat = north(3 * t), lon = 5, speed_mps = nil }
    end)
    -- 300 m over 120 s needs 2.5 m/s; at 3 m/s it fires at t = 120 (360 m).
    assert(m and at == 120, 'displacement: changed at ' .. tostring(at))
end

-- GPS jitter at rest never triggers.
do
    local d = P.new_detector()
    local m = run(d, 0, 600, 10, function(t)
        return { valid = true, lat = north((t % 20 == 0) and 15 or -15), lon = 5, speed_mps = 0.4 }
    end)
    assert(not m, 'jitter stays stationary')
end

-- Losing the fix while moving drops back to stationary after 180 s.
do
    local d = P.new_detector()
    run(d, 0, 100, 10, function(t) return { valid = true, lat = north(5 * t), lon = 5, speed_mps = 5 } end)
    assert(d.moving)
    local m, at = run(d, 110, 400, 10, function() return { valid = false } end)
    assert(not m and at == 290, 'no fix: changed at ' .. tostring(at))
end

print('motion_policy: ok')
