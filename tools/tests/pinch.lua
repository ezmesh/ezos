-- Host test for lua/util/pinch.lua and the multi-touch routing in
-- lua/ezui/touch_input.lua. Run `lua tools/tests/pinch.lua` from the repo root.
package.path = 'lua/?.lua;' .. package.path
local pinch = require('util.pinch')

local function P(...)
    local a = { ... }
    local out = {}
    for i = 1, #a, 2 do out[#out + 1] = { x = a[i], y = a[i + 1] } end
    return out
end

local function near(a, b, msg) assert(math.abs(a - b) < 1e-3, msg .. ': ' .. a .. ' vs ' .. b) end

-- First contact set only rebases.
local g = pinch.new()
local dx, dy, st = pinch.update(g, P(100, 100, 200, 100))
assert(dx == 0 and dy == 0 and st == 0, 'rebase on start')

-- Two-finger drag: midpoint moves 10 px right, no zoom.
dx, dy, st = pinch.update(g, P(110, 100, 210, 100))
assert(dx == 10 and dy == 0 and st == 0, 'two-finger pan')

-- Spread 100 -> 140 (1.4x): below threshold.
_, _, st = pinch.update(g, P(90, 100, 230, 100))
assert(st == 0, 'below zoom threshold')
-- 100 -> 160 (1.6x): one zoom-in step, reference rebased to 160.
local ax, ay
_, _, st, ax, ay = pinch.update(g, P(80, 100, 240, 100))
assert(st == 1, 'zoom in step, got ' .. st)
near(ax, 160, 'anchor x'); near(ay, 100, 'anchor y')
-- Holding the spread does not step again.
_, _, st = pinch.update(g, P(80, 100, 240, 100))
assert(st == 0, 'no repeat step')
-- Pinch 160 -> 100 (0.625x): one zoom-out step.
_, _, st = pinch.update(g, P(110, 100, 210, 100))
assert(st == -1, 'zoom out step, got ' .. st)
-- Jumping spread 100 -> 240 (2.4x, > 1.5^2) yields two steps at once.
_, _, st = pinch.update(g, P(40, 100, 280, 100))
assert(st == 2, 'two steps, got ' .. st)

-- Lifting one finger rebases: no jump to the remaining finger.
dx, dy, st = pinch.update(g, P(40, 100))
assert(dx == 0 and dy == 0 and st == 0, 'rebase on finger lift')
dx, dy = pinch.update(g, P(45, 103))
assert(dx == 5 and dy == 3, 'one-finger pan after pinch')
-- Adding it back rebases too.
dx, dy, st = pinch.update(g, P(45, 103, 300, 103))
assert(dx == 0 and dy == 0 and st == 0, 'rebase on finger add')
pinch.update(g, {})
assert(g.n == 0, 'reset on lift')

-- Fingers too close together: no zoom from jitter.
local c = pinch.new()
pinch.update(c, P(100, 100, 110, 100))
_, _, st = pinch.update(c, P(100, 100, 120, 100))
assert(st == 0, 'min spread guard')

-- zoom_center keeps the anchored world point fixed on screen.
-- Center tile (10, 20), anchor 64 px right of center, TILE 256.
local cx, cy = pinch.zoom_center(10, 20, 64, -32, 1, 256)
-- World point under anchor before: (10.25, 19.875); after zoom x2: (20.5, 39.75).
near(cx + 64 / 256, 20.5, 'zoom in anchor x')
near(cy - 32 / 256, 39.75, 'zoom in anchor y')
cx, cy = pinch.zoom_center(cx, cy, 64, -32, -1, 256)
near(cx, 10, 'zoom out restores x'); near(cy, 20, 'zoom out restores y')
cx, cy = pinch.zoom_center(10, 20, 0, 0, 2, 256)
near(cx, 40, 'anchored at center x'); near(cy, 80, 'anchored at center y')

-- ---------------------------------------------------------------------------
-- touch_input bridge: a second finger must cancel taps and route to
-- on_touch_multi; single-finger paths stay unchanged.
-- ---------------------------------------------------------------------------
local now = 0
local posted = {}
local subs = {}
_G.ez = {
    system = { millis = function() return now end },
    bus = {
        post = function(topic, data) posted[#posted + 1] = topic end,
        subscribe = function(topic, fn) subs[topic] = fn end,
    },
    storage = { get_pref = function(_, d) return d end, set_pref = function() end },
}
package.loaded['ezui.screen'] = {
    invalidate = function() end, notify_input = function() return false end,
    stack = { {} }, peek = function() return nil end,
}
package.loaded['services.input_lock'] = { is_locked = function() return false end }
package.loaded['ezui.theme'] = { SCREEN_W = 320, SCREEN_H = 240, STATUS_H = 20 }

local calls = {}
local handlers = {
    map_view = {
        on_touch_down  = function(_, x, y) calls[#calls + 1] = 'down' end,
        on_touch_drag  = function() calls[#calls + 1] = 'drag' end,
        on_touch_up    = function() calls[#calls + 1] = 'up' end,
        on_touch_multi = function(_, pts) calls[#calls + 1] = 'multi' .. #pts end,
    },
}
package.loaded['ezui.node'] = { handler = function(t) return handlers[t] end }
local map_node = { type = 'map_view', _x = 0, _y = 20, _aw = 320, _ah = 200 }
package.loaded['ezui.focus'] = { chain = { map_node }, index = 1 }

local ti = require('ezui.touch_input')
ti.init()
local function ev(topic, id, x, y) subs['touch/' .. topic]('touch/' .. topic, { id = id, x = x, y = y }) end
local function joined() return table.concat(calls, ',') end

-- Single tap still reaches on_touch_up and posts touch/tap.
ev('down', 0, 100, 100); now = now + 50; ev('up', 0, 100, 100)
assert(joined() == 'down,up', 'single tap: ' .. joined())
assert(posted[#posted] == 'touch/tap', 'tap posted')

-- Pinch: second finger -> multi routing, no up/tap at the end.
calls, posted = {}, {}
ev('down', 0, 100, 100)
ev('down', 1, 200, 100)
ev('move', 1, 240, 100)
ev('move', 0, 80, 100)
ev('up', 1, 240, 100)
ev('move', 0, 90, 100)
ev('up', 0, 90, 100)
assert(joined() == 'down,multi2,multi2,multi2,multi1,multi1,multi0', 'pinch: ' .. joined())
assert(#posted == 0, 'no tap / long press during multi-touch')

-- Primary lifts first: remaining finger never becomes a tap or drag.
calls, posted = {}, {}
ev('down', 3, 50, 50); ev('down', 4, 150, 50); ev('up', 3, 50, 50)
ev('move', 4, 160, 50); ev('up', 4, 160, 50)
assert(joined() == 'down,multi2,multi1,multi1,multi0', 'primary first: ' .. joined())
assert(#posted == 0, 'no tap after primary-first lift')

-- A stale contact (up never posted) does not leak into the next gesture.
calls, posted = {}, {}
ev('down', 5, 10, 30); ti.reset_gesture()
now = now + 10
ev('down', 6, 100, 100); now = now + 50; ev('up', 6, 100, 100)
assert(joined() == 'down,down,up', 'stale contact: ' .. joined())
assert(posted[#posted] == 'touch/tap', 'tap after stale contact')

print('pinch: all tests passed')
