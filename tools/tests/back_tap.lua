-- Host test: the top-bar back target (ezui.touch_input._back_hit) on
-- normal pushed screens and on fullscreen screens that draw their own
-- dl_top_bar with a back chevron (the Menu). The latter register their
-- target through ezui.screen.note_tree_back during the top screen's
-- draw; a tree drawn as a sheet's backdrop must not register.
-- Run: lua tools/tests/back_tap.lua
package.path = 'lua/?.lua;' .. package.path

local any
local mt = {}
mt.__index = function() return any end
mt.__call = function() return any end
any = setmetatable({}, mt)
ez = setmetatable({ system = { millis = function() return 0 end } },
    { __index = function() return any end })

-- Minimal ezui.screen carrying the real note_tree_back logic.
local top
local scr = { stack = { {}, {} }, invalidate = function() end,
              peek = function() return top end,
              back_allowed = function(inst) return not inst._def.no_back end,
              has_menu = function() return false end }
function scr.note_tree_back(w, bottom)
    if scr._drawing_inst and scr._drawing_inst == scr.peek() then
        scr._tree_back_w, scr._tree_back_h = w, bottom
    end
end
package.loaded['ezui.screen'] = scr
package.loaded['ezui.theme'] = { STATUS_H = 20, SCREEN_W = 320, SCREEN_H = 240,
                                 M = { TOP_H = 20 } }
local ti = require('ezui.touch_input')
local hit = ti._back_hit

-- Normal pushed screen: global bar; target reaches below the bar and is
-- at least BACK_MIN_W wide even with a short title.
top = { _def = {} }
scr.back_hit_w = 40
assert(hit(5, 5), 'chevron not hit')
assert(hit(ti.BACK_MIN_W - 1, 30), 'thumb area below bar missed')
assert(not hit(ti.BACK_MIN_W + 1, 5), 'hit right of target')
top = { _def = { no_back = true } }
assert(not hit(5, 5), 'no_back screen accepted back tap')

-- Fullscreen without its own bar: no target.
top = { _def = { fullscreen = true } }
scr.back_hit_w = nil
assert(not hit(5, 5), 'fullscreen without bar accepted back tap')

-- Fullscreen drawing its own bar while on top: registers, then hits.
scr._drawing_inst = top
scr.note_tree_back(57, 20)
scr._drawing_inst = nil
scr.back_hit_w, scr.back_hit_h = scr._tree_back_w, scr._tree_back_h
assert(hit(10, 10), 'Menu chevron not hit')
assert(hit(80, 2), 'Menu thumb width missed')
assert(not hit(10, 30), 'Menu target spills onto the tab strip')

-- Same tree drawn as the backdrop of a sheet: does not register.
local under = top
top = { _def = { fullscreen = true } }
scr._tree_back_w = nil
scr._drawing_inst = under
scr.note_tree_back(57, 20)
assert(scr._tree_back_w == nil, 'backdrop tree registered a back target')

-- Root screen: never.
scr.stack = { {} }
top = { _def = {} }
scr.back_hit_w = 40
assert(not hit(5, 5), 'root screen accepted back tap')
print('back tap tests passed')
