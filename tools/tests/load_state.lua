-- Host test for async-load outcomes (issues #526, #528, #512):
--  * ezui.load_state.watchdog fires once, and settle() drops late results
--  * the Map screen ends in the "no archive" state when /sd/maps is empty
--  * the text editor with no path opens an empty buffer instead of waiting
--  * confirm dialogs focus the primary unless the action is destructive
-- Run: lua tools/tests/load_state.lua
package.path = 'lua/?.lua;' .. package.path

local any
local mt = {}
mt.__index = function() return any end
mt.__call = function() return any end
for _, op in ipairs({ '__add', '__sub', '__mul', '__div', '__mod', '__unm',
                      '__idiv', '__concat', '__lt', '__le' }) do
    mt[op] = function() return 0 end
end
any = setmetatable({}, mt)

-- Fake timers: set_timer records callbacks, fire() runs them.
local timers, next_id = {}, 1
local function fire_all()
    local t = timers; timers = {}
    for _, cb in pairs(t) do cb() end
end

ez = setmetatable({
    system = {
        set_timer = function(_, cb) local id = next_id; next_id = id + 1; timers[id] = cb; return id end,
        cancel_timer = function(id) timers[id] = nil end,
        millis = function() return 0 end,
    },
    storage = {
        exists = function() return false end,
        list_dir = function() return {} end,
        get_pref = function(_, d) return d end,
    },
    log = function() end,
}, { __index = function() return any end })

local focus = { index = 0, enter_edit = function() end, exit_edit = function() end }
package.loaded['ezui.focus'] = focus
package.loaded['ezui.async'] = { task = function(fn) fn() end, begin = function() end, done = function() end }
for _, m in ipairs({ 'ezui', 'ezui.theme', 'ezui.screen', 'ezui.dl', 'ezui.node',
                     'ezui.touch_input', 'ezui.dialog', 'screens.dialog.sheet' }) do
    package.loaded[m] = any
end
local real_require = require
require = function(name)
    if package.loaded[name] then return package.loaded[name] end
    if name:match('^screens%.') or name == 'ezui.load_state' then return real_require(name) end
    local ok, mod = pcall(real_require, name)
    if ok and type(mod) == 'table' then return mod end
    return any
end

local fails = 0
local function check(cond, msg)
    if not cond then fails = fails + 1; print('FAIL: ' .. msg) else print('ok   ' .. msg) end
end

-- watchdog
local ls = require('ezui.load_state')
local fired = 0
local settle = ls.watchdog(100, function() fired = fired + 1 end)
check(settle() == true, 'settle before timeout applies the result')
fire_all()
check(fired == 0, 'watchdog does not fire after settle')
check(settle() == false, 'second settle is rejected')
fired = 0
settle = ls.watchdog(100, function() fired = fired + 1 end)
fire_all(); fire_all()
check(fired == 1, 'watchdog fires exactly once')
check(settle() == false, 'late result after timeout is dropped')

-- fake screen instance with set_state
local function inst_of(def, state)
    local inst = setmetatable({ _state = state or {} }, { __index = def })
    function inst:set_state(t) for k, v in pairs(t) do self._state[k] = v end end
    function inst:get_state() return self._state end
    return inst
end

-- Map with no archive anywhere
local Map = require('screens.tools.map')
local m = inst_of(Map, Map.initial_state and Map.initial_state('/sd/maps/world.tdmap') or {})
local ok, err = pcall(m.on_enter, m)
check(ok, 'map on_enter runs (' .. tostring(err) .. ')')
check(m._state.error ~= nil and m._state.no_archive == true, 'map without archive ends in no_archive state')
check(m._state.loading == false, 'map is not loading any more')

-- Text editor without a path
local Editor = require('screens.apps.editor')
local e = inst_of(Editor, Editor.initial_state(nil))
e:on_enter()
check(e._loaded == true and e._editor_node._lines[1] == '', 'editor with no path opens an empty buffer immediately')

-- Confirm dialog focus
local C = require('screens.dialog.confirm')
local c = inst_of(C, C.initial_state({ ok_label = 'Save' }))
focus.index = 0; c:on_enter(false)
check(focus.index == 2, 'non-destructive confirm focuses OK')
c = inst_of(C, C.initial_state({ ok_label = 'Delete' }))
focus.index = 0; c:on_enter(false)
check(focus.index == 1, 'destructive confirm focuses Cancel')

if fails > 0 then print(fails .. ' failure(s)'); os.exit(1) end
print('all passed')
