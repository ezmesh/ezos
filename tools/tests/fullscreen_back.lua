-- Host test: fullscreen screens draw no top bar and no back chevron, so
-- the physical back-arrow key (BACKSPACE) must leave them (issue #458).
-- Loads each screen module against permissive stubs and checks that
-- handle_key(BACKSPACE) returns "pop" in the default state.
-- Run: lua tools/tests/fullscreen_back.lua
package.path = 'lua/?.lua;packages/?.lua;' .. package.path

-- A value that tolerates any field access, call or arithmetic, so module
-- top-level code that touches ez.* / theme / ui does not error on host.
local any
local mt = {}
mt.__index = function() return any end
mt.__call = function() return any end
for _, op in ipairs({ '__add', '__sub', '__mul', '__div', '__mod', '__unm',
                      '__idiv', '__concat', '__lt', '__le' }) do
    mt[op] = function() return 0 end
end
any = setmetatable({}, mt)
ez = any

local real_require = require
local function stub_require(name)
    if name:match('^screens%.') or name:match('^packages%.') then
        return real_require(name)
    end
    local ok, mod = pcall(real_require, name)
    if ok and type(mod) == 'table' then return mod end
    return any
end
require = stub_require
for _, m in ipairs({ 'ezui', 'ezui.theme', 'ezui.screen', 'ezui.dl',
                     'ezui.focus', 'ezui.node', 'ezui.touch_input' }) do
    package.loaded[m] = any
end

local screens = {
    'screens.games.solitaire', 'screens.games.breakout',
    'screens.games.sudoku', 'screens.games.minesweeper',
    'screens.tools.pixel_fix', 'wasteland.main',
}
local failed = 0
for _, path in ipairs(screens) do
    local ok, def = pcall(require, path)
    if not ok then
        print('LOAD FAIL ' .. path .. ': ' .. tostring(def)); failed = failed + 1
    else
        local inst = setmetatable({ _state = {} }, { __index = def })
        local ok2, r = pcall(def.handle_key, inst,
            { special = 'BACKSPACE', valid = true })
        if not ok2 or r ~= 'pop' then
            print('FAIL ' .. path .. ': ' .. tostring(r)); failed = failed + 1
        end
    end
end
assert(failed == 0, failed .. ' screen(s) ignore BACKSPACE')
print('fullscreen back tests passed')
