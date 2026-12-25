-- Host test: hint bar selection and anchoring (issues #500, #501, #510).
--   * ezui.hints merges the focused widget's hints with the screen's,
--     adds/removes Alt+M, and fits the set into the bar width keeping
--     Back, then Alt+M, then the primary hint.
--   * a vbox whose last child is a hint bar draws that bar at the bottom
--     edge even when the content above is taller than the screen.
-- Run: lua tools/tests/hint_bar.lua
package.path = 'lua/?.lua;' .. package.path

local fails = 0
local function check(cond, msg)
    if not cond then print('FAIL ' .. msg); fails = fails + 1 end
end
local function keys(list)
    local t = {}
    for _, h in ipairs(list) do t[#t + 1] = h[1] .. ':' .. (h[2] or '') end
    return table.concat(t, ' ')
end

local H = require('ezui.hints')

-- Fixed-width font model: 6 px per character, keycap = text + 6.
local function measure(cw)
    return {
        key = function(k) return #k * cw + 6 end,
        text = function(s) return #s * cw end,
    }
end
local M6, M8 = measure(6), measure(8)

-- merge: focused widget owns enter/lr, screen keeps the rest.
do
    local screen_h = { { 'lr', 'adjust' }, { 'enter', 'toggle' }, { 'back', 'back' } }
    local m = H.merge({ { 'enter', 'choose' } }, screen_h)
    check(keys(m) == 'enter:choose back:back', 'merge drops screen focus keys: ' .. keys(m))
    check(keys(H.merge(nil, screen_h)) == keys(screen_h), 'merge without context')
    local m2 = H.merge({ { 'enter', 'open' } }, { { 'S', 'search' }, { 'back', 'back' } })
    check(keys(m2) == 'enter:open S:search back:back', 'merge keeps letters: ' .. keys(m2))
end

-- widget defaults
do
    check(keys(H.widget_hints({ type = 'toggle' })) == 'enter:toggle', 'toggle default')
    check(keys(H.widget_hints({ type = 'slider' })) == 'lr:adjust', 'slider default')
    check(keys(H.widget_hints({ type = 'button', label = 'Start' })) == 'enter:start', 'button label')
    check(H.widget_hints({ type = 'list_item' }) == nil, 'list_item has no default')
    check(keys(H.widget_hints({ type = 'list_item', hints = { { 'enter', 'open' } } }))
        == 'enter:open', 'explicit hints win')
    check(H.widget_hints({ type = 'toggle', hints = false }) == nil, 'hints = false opts out')
end

-- prepare: Alt+M added before Back when a menu exists, removed otherwise.
do
    local p = H.prepare({ { 'enter', 'open' }, { 'back', 'back' } }, true)
    check(keys(p) == 'enter:open Alt+M:more back:back', 'prepare adds more: ' .. keys(p))
    local q = H.prepare({ { 'ud', 'scroll' }, { 'Alt+M', 'actions' }, { 'back', 'back' } }, false)
    check(keys(q) == 'ud:scroll back:back', 'prepare drops dead Alt+M: ' .. keys(q))
end

-- fit: everything fits -> unchanged, no overflow.
do
    local hs = { { 'enter', 'open' }, { 'back', 'back' } }
    local shown, over = H.fit(hs, 320, M6)
    check(keys(shown) == 'enter:open back:back' and #over == 0, 'fit no-op')
end

-- fit: too wide -> labels shortened first.
do
    local hs = { { 'enter', 'start here' }, { 'S', 'search' }, { 'back', 'back' } }
    local full = H.total_width(hs, M8)
    local shown, over = H.fit(hs, full - 8, M8)
    check(#over == 0 and shown[1][2] == 'start', 'fit shortens: ' .. keys(shown))
end

-- fit: much too wide -> Back kept, primary kept, rest overflow into Alt+M.
do
    local hs = {
        { 'enter', 'open' }, { 'S', 'search' }, { 'F', 'filter' },
        { 'R', 'reload' }, { 'C', 'clear' }, { 'back', 'back' },
    }
    local shown, over = H.fit(hs, 240, M8)
    local s = keys(shown)
    check(s:find('back:back', 1, true) ~= nil, 'Back kept: ' .. s)
    check(s:find('^enter:') ~= nil, 'primary kept first: ' .. s)
    check(s:find('Alt+M:', 1, true) ~= nil, 'Alt+M shown when hints overflow: ' .. s)
    check(#over >= 1, 'overflow reported')
    check(H.total_width(shown, M8) <= 240, 'shown fits')
    -- Overflow are the lowest priority (last non-back) hints.
    check(over[#over][1] == 'C', 'last hint dropped first: ' .. keys(over))
    -- Original order kept, Back last.
    check(shown[#shown][1] == 'back', 'Back stays last')
end

-- fit: tiny width -> Back is still there.
do
    local hs = { { 'enter', 'select' }, { 'S', 'search' }, { 'back', 'back' } }
    local shown = H.fit(hs, 60, M8)
    check(keys(shown):find('back', 1, true) ~= nil, 'Back survives tiny bar: ' .. keys(shown))
end

-- Layout anchoring ---------------------------------------------------------

local any
any = setmetatable({}, { __index = function() return any end,
                         __call = function() return any end })
ez = any
package.loaded['ezui.theme'] = {
    M = { HINT_H = 16 }, color = function() return 0 end,
    font_height = function() return 10 end, text_width = function() return 0 end,
}
local node = require('ezui.node')
require('ezui.layout')

local drawn = {}
node.register('dl_hint_bar', {
    measure = function(n, mw) return mw, n.h or 16 end,
    draw = function(n, d, x, y, w, h) drawn.hint = { y = y, h = h } end,
})
node.register('block', {
    measure = function(n, mw) return mw, n.h end,
    draw = function(n, d, x, y, w, h) end,
})
local clips = {}
local d = {
    fill_rect = function() end,
    set_clip_rect = function(x, y, w, h) clips[#clips + 1] = { y = y, h = h } end,
    clear_clip_rect = function() end,
}

for _, case in ipairs({ { 16, 'normal' }, { 26, 'large' } }) do
    local hint_h, name = case[1], case[2]
    -- Overflowing content: 300 px of blocks above the bar in a 220 px area.
    local root = { type = 'vbox', children = {
        { type = 'block', h = 150 }, { type = 'block', h = 150 },
        { type = 'dl_hint_bar', h = hint_h },
    } }
    node.measure(root, 320, 220)
    drawn, clips = {}, {}
    node.draw(root, d, 0, 20, 320, 220)
    check(drawn.hint and drawn.hint.y == 20 + 220 - hint_h,
        name .. ': bar anchored at bottom on overflow, y=' .. tostring(drawn.hint and drawn.hint.y))
    check(#clips == 1 and clips[1].h == 220 - hint_h, name .. ': content clipped above bar')
    check(root._overflow == 300 - (220 - hint_h), name .. ': overflow recorded')

    -- Short content without a spacer: the bar still sits at the bottom.
    local short = { type = 'vbox', children = {
        { type = 'block', h = 40 }, { type = 'dl_hint_bar', h = hint_h },
    } }
    node.measure(short, 320, 220)
    drawn, clips = {}, {}
    node.draw(short, d, 0, 20, 320, 220)
    check(drawn.hint and drawn.hint.y == 240 - hint_h, name .. ': short content bar at bottom')
    check(#clips == 0, name .. ': no clip when content fits')
end

assert(fails == 0, fails .. ' hint bar check(s) failed')
print('hint bar tests passed')
