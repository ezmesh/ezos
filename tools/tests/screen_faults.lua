-- Host test: screen fault containment (issue #479) and dropdown cancel
-- with the back key (issue #480).
--
-- A screen whose build, update, draw, key handler or on_enter raises must
-- not take the screen manager down: the error is logged, the screen shows
-- an error card, Back pops it and the screen below keeps working.
--
-- Uses the real ezui.screen and ezui.widgets against stubbed ez.*.
-- Run: lua tools/tests/screen_faults.lua
package.path = 'lua/?.lua;' .. package.path

-- A value that tolerates any field access, call or arithmetic, so module
-- top-level code that touches ez.* / theme does not error on host.
local any
local amt = {}
amt.__index = function() return any end
amt.__call = function() return any end
for _, op in ipairs({ '__add', '__sub', '__mul', '__div', '__mod', '__unm',
                      '__idiv', '__concat', '__lt', '__le' }) do
    amt[op] = function() return 0 end
end
any = setmetatable({}, amt)
local function permissive(t)
    return setmetatable(t, { __index = function() return any end })
end

local clock = 100000
local logs = {}
local keys = {}  -- queue read by ez.keyboard.read
ez = permissive({
    system = permissive({ millis = function() return clock end }),
    keyboard = permissive({ read = function() return table.remove(keys, 1) end }),
    storage = permissive({ get_pref = function(_, d) return d end }),
    display = permissive({}),
    log = function(msg) logs[#logs + 1] = msg end,
})
log = function() end
spawn = function() end
run_gc = function() end

-- Drawing is stubbed; node.draw runs a per-tree hook so a test can make
-- drawing raise. The focus stub routes keys to the screen's handle_key,
-- like the real focus.handle_key does when nothing is focused.
local drawn = {}
local node_stub = permissive({
    draw = function(tree, d)
        drawn[#drawn + 1] = tree
        if tree.on_draw then tree.on_draw() end
    end,
    measure = function() end,
})
local focus_stub = permissive({
    chain = {}, index = 0, editing = false,
    rebuild = function() end, _update_marks = function() end,
    exit_edit = function() end, enter_edit = function() end,
})
focus_stub.handle_key = function(key, inst)
    if inst.handle_key then return inst:handle_key(key) end
    if key.special == "BACKSPACE" then return "pop" end
    return nil
end

local real_require = require
local REAL = { ['ezui.screen'] = true, ['ezui.widgets'] = true }
require = function(name)
    if REAL[name] then return real_require(name) end
    if package.loaded[name] then return package.loaded[name] end
    return any
end
for _, m in ipairs({ 'ezui', 'ezui.theme', 'ezui.dl', 'ezui.async', 'ezui.text',
                     'util.kinetic', 'services.ui_restore', 'services.ui_sounds' }) do
    package.loaded[m] = any
end
package.loaded['ezui.touch_input'] = permissive({ tick_fling = function() return false end })
package.loaded['ezui.node'] = node_stub
package.loaded['ezui.focus'] = focus_stub
package.loaded['ezui.screensaver'] = permissive({
    is_active = function() return false end,
    next_frame_in = function() return nil end,
    wants_frame = function() return false end,
})
package.loaded['services.input_lock'] = { is_locked = function() return false end }
package.loaded['services.lockscreen'] = permissive({ is_locked = function() return false end })
package.loaded['services.accessibility'] = permissive({
    translate_raw = function(k) return k end,
    translate_nav = function(k) return k end,
    focus_detail = function() return false end,
})

local screen = real_require('ezui.screen')
screen._quiet = true
screen.notify_input = function() return false end
screen.update_status = function() end

local failed = 0
local function check(cond, msg)
    if not cond then print('FAIL ' .. msg); failed = failed + 1 end
end
local function logged(text)
    for _, l in ipairs(logs) do
        if l:find(text, 1, true) then return true end
    end
    return false
end
local function press(special)
    keys[#keys + 1] = { valid = true, special = special }
    clock = clock + 1000  -- past the pop cooldown
end
-- One main-loop pass. Fails the test (instead of the process) if the
-- screen manager lets an error escape.
local function pass(label)
    local ok, err = pcall(screen.update)
    check(ok, label .. ': screen.update raised: ' .. tostring(err))
    clock = clock + 1000
end

local root_def = { title = 'Root', build = function() return { name = 'root' } end }
local function reset()
    screen.stack = {}
    logs = {}
    screen.push(screen.create(root_def, {}))
end

-- 1. build raises on push.
do
    reset()
    local inst = screen.create({ title = 'BadBuild',
        build = function() error('build boom') end }, {})
    local ok = pcall(screen.push, inst)
    check(ok, 'build: push did not raise')
    check(inst._fault and inst._fault.phase == 'build', 'build: screen faulted')
    check(logged('build boom'), 'build: error logged')
    pass('build')
    check(screen.depth() == 2, 'build: still on the stack')
    press('BACKSPACE'); pass('build back')
    check(screen.depth() == 1 and screen.peek().title == 'Root', 'build: Back pops it')
    check(not screen.peek()._fault, 'build: root unaffected')
end

-- 2. update raises: called once, then no more; loop may idle.
do
    reset()
    local calls = 0
    local inst = screen.create({ title = 'BadUpdate',
        build = function() return {} end,
        update = function() calls = calls + 1; error('update boom') end }, {})
    screen.push(inst)
    pass('update 1')
    pass('update 2')
    check(calls == 1, 'update: not called again after the fault, got ' .. calls)
    check(inst._fault and inst._fault.phase == 'update', 'update: faulted')
    pass('update 3')
    local ok, wait = pcall(screen.update)
    check(ok and wait > 0, 'update: loop idles on a faulted screen, wait=' .. tostring(wait))
    press('BACKSPACE'); pass('update back')
    check(screen.depth() == 1, 'update: Back pops it')
end

-- 3. draw raises: card drawn instead, tree not drawn again.
do
    reset()
    local bad_tree = { on_draw = function() error('draw boom') end }
    local inst = screen.create({ title = 'BadDraw',
        build = function() return bad_tree end }, {})
    screen.push(inst)
    drawn = {}
    pass('draw 1')
    check(inst._fault and inst._fault.phase == 'draw', 'draw: faulted')
    screen.dirty = true
    drawn = {}
    pass('draw 2')
    local again = false
    for _, t in ipairs(drawn) do if t == bad_tree then again = true end end
    check(not again, 'draw: faulted tree not drawn again')
    press('ESCAPE'); pass('draw back')
    check(screen.depth() == 1, 'draw: ESCAPE also pops it')
    screen.dirty = true
    drawn = {}
    pass('draw root')
    local root_drawn = false
    for _, t in ipairs(drawn) do if t.name == 'root' then root_drawn = true end end
    check(root_drawn, 'draw: root screen draws again')
end

-- 4. handle_key raises.
do
    reset()
    local inst = screen.create({ title = 'BadKey',
        build = function() return {} end,
        handle_key = function() error('key boom') end }, {})
    screen.push(inst)
    press('DOWN'); pass('key')
    check(inst._fault and inst._fault.phase == 'key', 'key: faulted')
    press('DOWN'); pass('key 2')
    check(screen.depth() == 2, 'key: other keys ignored on the card')
    press('BACKSPACE'); pass('key back')
    check(screen.depth() == 1, 'key: Back pops it')
end

-- 5. on_enter raises; on_exit raising does not block the pop.
do
    reset()
    local inst = screen.create({ title = 'BadEnter',
        build = function() return {} end,
        on_enter = function() error('enter boom') end,
        on_exit = function() error('exit boom') end }, {})
    check(pcall(screen.push, inst), 'enter: push did not raise')
    check(inst._fault and inst._fault.phase == 'enter', 'enter: faulted')
    press('BACKSPACE'); pass('enter back')
    check(screen.depth() == 1, 'enter: popped despite on_exit raising')
    check(logged('exit boom'), 'enter: on_exit error logged')
end

-- 6. A faulted root screen retries on Back instead of popping.
do
    local fail = true
    screen.stack = {}
    local root = screen.create({ title = 'Flaky',
        build = function() if fail then error('flaky') end return {} end }, {})
    screen.push(root)
    check(root._fault ~= nil, 'root: faulted')
    fail = false
    press('BACKSPACE'); pass('root back')
    check(screen.depth() == 1 and not root._fault and root._tree, 'root: Back rebuilt it')
end

-- 7. Dropdown: BACKSPACE closes an open list and keeps the value (#480).
do
    local handlers = {}
    node_stub.register = function(name, h) handlers[name] = h end
    package.loaded['ezui.widgets'] = nil
    real_require('ezui.widgets')
    local dd = handlers.dropdown
    check(dd ~= nil, 'dropdown: handler registered')
    if dd then
        reset()
        local n = { type = 'dropdown', options = { 'a', 'b', 'c' }, value = 1 }
        local changed = false
        n.on_change = function() changed = true end
        dd.on_activate(n)
        check(n._open, 'dropdown: opened')
        dd.on_key(n, { special = 'DOWN' })
        local r = dd.on_key(n, { special = 'BACKSPACE' })
        check(r == 'handled', 'dropdown: BACKSPACE handled')
        check(not n._open, 'dropdown: BACKSPACE closed it')
        check(n.value == 1 and not changed, 'dropdown: value unchanged on cancel')
        dd.on_activate(n)
        dd.on_key(n, { special = 'ESCAPE' })
        check(not n._open, 'dropdown: ESCAPE still closes it')
    end
end

if failed > 0 then
    print(failed .. ' failure(s)')
    os.exit(1)
end
print('screen_faults: ok')
