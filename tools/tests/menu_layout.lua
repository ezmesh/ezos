-- Host test: main menu and onboarding layout (issues #535, #536, #544, #545).
--   * every `mod = "..."` target in lua/screens/menu.lua is a real file,
--     so a menu restructure cannot leave a row pointing nowhere;
--   * the Settings tab is called SETTINGS and ends with Power off;
--   * each icon a menu row names exists in ezui.pixel_icons or is one of
--     the aliases dl.lua resolves;
--   * the onboarding step counter counts required and optional steps
--     together, and TX spacing is no longer a step.
-- Run: lua tools/tests/menu_layout.lua
package.path = 'lua/?.lua;lua/?/init.lua;' .. package.path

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

local menu = read('lua/screens/menu.lua')
local n = 0
for mod in menu:gmatch('mod%s*=%s*"([%w_%.]+)"') do
    n = n + 1
    local path = 'lua/' .. mod:gsub('%.', '/') .. '.lua'
    local f = io.open(path, 'rb')
    check(f ~= nil, 'menu target ' .. mod .. ' has no ' .. path)
    if f then f:close() end
end
check(n > 40, 'expected over 40 menu targets, found ' .. n)

check(menu:find('short = "SETTINGS"', 1, true), 'no SETTINGS tab')
local system = menu:match('id%s*=%s*"system".-\n    },\n')
check(system ~= nil, 'settings tab block not found')
if system then
    local last
    for t in system:gmatch('{ title = "([^"]+)"') do last = t end
    check(last == 'Power off', 'last settings row is ' .. tostring(last))
    local sections = 0
    for _ in system:gmatch('{ section = "') do sections = sections + 1 end
    check(sections == 4, 'expected 4 settings sections, found ' .. sections)
end

local icons = require('ezui.pixel_icons')
local dl_src = read('lua/ezui/dl.lua')
local aliases = {}
for name in dl_src:match('local ICON_ALIAS = (%b{})'):gmatch('([%w_]+)%s*=%s*"') do
    aliases[name] = true
end
for icon in menu:gmatch('icon = "([%w_]+)"') do
    check(icons[icon] ~= nil or aliases[icon], 'menu icon ' .. icon .. ' does not exist')
end

_G.ez = { storage = { get_pref = function(_, d) return d end } }
local ob = require('screens.onboarding')
local total = #ob.REQUIRED + #ob.OPTIONAL
check(total == 10, 'expected 10 onboarding steps, found ' .. total)
check(ob.progress_label(ob.REQUIRED[1]) == 'Step 1 / ' .. total, ob.progress_label(ob.REQUIRED[1]))
check(ob.progress_label(ob.OPTIONAL[#ob.OPTIONAL]) == 'Optional ' .. total .. ' / ' .. total,
    ob.progress_label(ob.OPTIONAL[#ob.OPTIONAL]))
for _, p in ipairs(ob.REQUIRED) do
    check(p ~= 'screens.onboarding.tx_throttle', 'TX spacing is still an onboarding step')
    check(io.open('lua/' .. p:gsub('%.', '/') .. '.lua') ~= nil, 'missing step ' .. p)
end

if fails > 0 then
    print(fails .. ' failure(s)')
    os.exit(1)
end
print('menu_layout: ok')
