-- Run from the repository root: tools/bin/lua32 tools/tests/touch_scroll_hit.lua
-- Issue #457: touch hit-testing must respect scroll viewports. Rows
-- scrolled out of (or clipped by) a list keep their layout rects, which
-- can overlap the status and hint bars; a tap there must not hit them.
package.path = 'lua/?.lua;' .. package.path
ez = {
    storage = { get_pref = function(_, d) return d end },
    system = { millis = function() return 0 end },
    bus = { subscribe = function() end, post = function() end },
}
package.loaded['ezui.focus'] = { chain = {} }
package.loaded['ezui.node'] = { handler = function() return nil end }
local focus = package.loaded['ezui.focus']
local node = require('ezui.node')
local ti = require('ezui.touch_input')

local function rect(n, x, y, w, h) n._x, n._y, n._aw, n._ah = x, y, w, h; return n end

-- A list viewport from y=20 to y=200, scrolled so that row 1 sits at
-- y=-10 (under the status bar), row 2 at 20..48 straddles nothing, row 3
-- at 190..218 is cut by the hint bar, row 4 at 230 is fully below.
local scroll = rect({ type = 'scroll' }, 0, 20, 320, 180)
local rows = {}
for i, y in ipairs({ -10, 20, 190, 230 }) do
    rows[i] = rect({ type = 'list_item', _scroll_parent = scroll, id = i }, 0, y, 320, 28)
end
focus.chain = rows

local function hit(x, y) local n = ti._hit_test(x, y); return n and n.id end
assert(hit(10, 5) == nil, 'tap on status bar hit a row scrolled above the viewport')
assert(hit(10, 25) == 2, 'visible row at its scrolled position')
assert(hit(10, 195) == 3, 'visible part of a partly clipped row')
assert(hit(10, 205) == nil, 'tap on hint bar hit the clipped part of a row')
assert(hit(10, 235) == nil, 'row fully below the viewport')

-- hide_partial_top: the scroll leaves the top `_clip_top` px blank.
scroll._clip_top = 10
assert(hit(10, 25) == nil, 'blanked partial row at the top')
assert(hit(10, 35) == 2, 'below the blanked strip')
scroll._clip_top = nil

-- Nested scrolls: the point must be inside every enclosing viewport.
local outer = rect({ type = 'scroll' }, 0, 100, 320, 60)
scroll._outer_scroll = outer
assert(hit(10, 25) == nil, 'outside the outer viewport')
rows[2]._y = 110
assert(hit(10, 115) == 2, 'inside both viewports')

-- Rows outside any scroll behave as before.
focus.chain = { rect({ type = 'button', id = 'b' }, 0, 0, 50, 20) }
assert(hit(5, 5) == 'b')

print('touch_scroll_hit: ok')
