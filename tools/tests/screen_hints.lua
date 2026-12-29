-- Host test: hint bars on user-facing screens and the game hint timer
-- (issues #488, #502, #503).
--   * every screen listed below draws the standard hint bar (ui.hint_bar,
--     dl.draw_bottom_hints or ezui.game_hints) and none of them draws a
--     home-grown key line ("R:new", "[Q:exit]", "Arrows to steer").
--   * ezui.game_hints shows the bar for SHOW_MS after arm(), and always
--     when forced.
--   * the screens that swallow Back declare `no_back`.
-- Run: lua tools/tests/screen_hints.lua
package.path = 'lua/?.lua;' .. package.path

local fails = 0
local function check(cond, msg)
    if not cond then print('FAIL ' .. msg); fails = fails + 1 end
end

local function read(path)
    local f = assert(io.open(path, 'rb'))
    local s = f:read('a')
    f:close()
    return s
end

local SCREENS = {
    'tools/help', 'tools/search', 'chat/channel_add', 'chat/event_compose',
    'onboarding/theme', 'tools/file_transfer', 'tools/meshtastic',
    'tools/navigation', 'tools/map', 'apps/calculator', 'apps/paint',
    'dev/prefs_editor', 'games/snake', 'games/tetris_leaderboard',
    'apps/editor', 'games/minesweeper', 'games/sudoku', 'games/solitaire',
    'games/tetris', 'tools/pixel_fix',
}
local HOME_GROWN = { 'R:new', 'Q:quit', '%[Q:exit%]', 'Arrows to steer',
    'Alt%+S save  Alt%+O', 'R: retry', 'Enter:sel', '1%-9:place' }

for _, name in ipairs(SCREENS) do
    local src = read('lua/screens/' .. name .. '.lua')
    check(src:find('hint_bar', 1, true) or src:find('draw_bottom_hints', 1, true)
        or src:find('game_hints', 1, true), name .. ': no hint bar')
    for _, pat in ipairs(HOME_GROWN) do
        check(not src:find(pat), name .. ': home-grown hint text ' .. pat)
    end
end

-- Screens that swallow Back declare it.
check(read('lua/screens/onboarding/welcome.lua'):find('no_back = true', 1, true), 'welcome no_back')
check(read('lua/screens/tools/lockscreen.lua'):find('no_back = true', 1, true), 'lockscreen no_back')
check(read('lua/screens/onboarding/passphrase.lua'):find('Passphrase.no_back', 1, true), 'passphrase no_back')

-- game_hints timing with a fake clock.
local now, timers = 1000, {}
_G.ez = { system = {
    millis = function() return now end,
    set_timer = function(ms, fn) timers[#timers + 1] = { ms = ms, fn = fn }; return #timers end,
    cancel_timer = function() end,
} }
package.loaded['ezui.screen'] = { invalidate = function() end }
local drawn = 0
package.loaded['ezui.dl'] = { draw_bottom_hints = function() drawn = drawn + 1; return 224 end }
local GH = require('ezui.game_hints')
check(not GH.visible(), 'hidden before arm')
GH.arm()
check(GH.visible(), 'visible after arm')
check(#timers == 1 and timers[1].ms > GH.SHOW_MS, 'redraw timer scheduled after the window')
check(GH.draw(nil, 0, 0, 320, 240, {}) == 224, 'draw returns bar y while visible')
now = now + GH.SHOW_MS + 1
check(not GH.visible(), 'hidden after SHOW_MS')
check(GH.draw(nil, 0, 0, 320, 240, {}) == nil, 'draw is a no-op when hidden')
check(GH.draw(nil, 0, 0, 320, 240, {}, true) == 224, 'force draws')
GH.arm(); GH.hide()
check(not GH.visible(), 'hide()')
check(drawn == 2, 'drawn twice')

assert(fails == 0, fails .. ' screen hint check(s) failed')
print('screen hint tests passed')
