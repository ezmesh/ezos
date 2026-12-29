-- Host test: screen lifecycle contract (issues #439, #456).
--
-- on_enter(false) runs once per push, on_enter(true) on every resume after
-- something on top is popped; on_leave/on_exit pair with them. Screens
-- that start timers or bus subscriptions must not stack a second copy on
-- resume, and games must not restart. Direct touch subscribers on a
-- covered screen must see touch_input.blocked(inst) == true.
--
-- Uses the real ezui.screen and ezui.touch_input against stubbed ez.*,
-- counting live timers and bus subscriptions.
-- Run: lua tools/tests/screen_lifecycle.lua
package.path = 'lua/?.lua;packages/?.lua;' .. package.path

-- A value that tolerates any field access, call or arithmetic, so module
-- top-level code that touches ez.* / theme / ui does not error on host.
local any
local amt = {}
amt.__index = function() return any end
amt.__call = function() return any end
for _, op in ipairs({ '__add', '__sub', '__mul', '__div', '__mod', '__unm',
                      '__idiv', '__concat', '__lt', '__le' }) do
    amt[op] = function() return 0 end
end
any = setmetatable({}, amt)

-- Live timer / subscription bookkeeping.
local timers, subs, next_id = {}, {}, 0
local function count(t) local n = 0 for _ in pairs(t) do n = n + 1 end return n end
local function new_timer(_, fn) next_id = next_id + 1; timers[next_id] = fn; return next_id end
local clock = 0

local function permissive(t)
    return setmetatable(t, { __index = function() return any end })
end
ez = permissive({
    system = permissive({
        millis = function() return clock end,
        set_interval = new_timer,
        set_timer = new_timer,
        cancel_timer = function(id) timers[id] = nil end,
        get_time_unix = function() return 0 end,
    }),
    bus = permissive({
        subscribe = function(topic, fn)
            next_id = next_id + 1; subs[next_id] = { topic = topic, fn = fn }
            return next_id
        end,
        unsubscribe = function(id) subs[id] = nil end,
        post = function() end,
    }),
    storage = permissive({
        get_pref = function(_, d) return d end,
        set_pref = function() end,
    }),
    log = function() end,
})
log = function() end
spawn = function() end
run_gc = function() end

local function post(topic, data)
    for _, s in pairs(subs) do
        if s.topic == topic then s.fn(topic, data) end
    end
end

-- Stub everything except the modules under test and the screen sources.
local real_require = require
local REAL = { ['ezui.screen'] = true, ['ezui.touch_input'] = true }
require = function(name)
    if REAL[name] or name:match('^screens%.') or name:match('^packages%.') then
        return real_require(name)
    end
    if package.loaded[name] then return package.loaded[name] end
    return any
end
for _, m in ipairs({ 'ezui', 'ezui.theme', 'ezui.dl', 'ezui.focus',
                     'ezui.node', 'ezui.async', 'util.kinetic',
                     'services.input_lock', 'services.lockscreen' }) do
    package.loaded[m] = any
end
-- Screens size their layout from the panel; give them the T-Deck's.
package.loaded['ezui.theme'] = permissive({ SCREEN_W = 320, SCREEN_H = 240,
    METRICS = { normal = permissive({ TOP_H = 20 }) },
    M = permissive({ COMPACT = false, WIDE = false, CLASS = 'normal' }),
    size_class = function() return 'normal' end })
package.loaded['services.input_lock'] = { is_locked = function() return false end }
package.loaded['services.lockscreen'] = permissive({ is_locked = function() return false end,
    cooldown_remaining = function() return 0 end })
package.loaded['services.log_persist'] = {
    read_tail = function() return '' end, flush = function() end,
    position = function() return 0, 0 end, read_current = function() return nil end }
package.loaded['ezui.focus'] = permissive({ chain = {}, index = 0, editing = false,
    rebuild = function() end, enter_edit = function() end,
    _update_marks = function() end })

local screen = require('ezui.screen')
local ti = require('ezui.touch_input')
screen._quiet = true

local failed = 0
local function check(cond, msg)
    if not cond then print('FAIL ' .. msg); failed = failed + 1 end
end

-- A plain overlay (dialog / menu sheet stand-in).
local function overlay()
    return screen.create({ title = 'Dialog', build = function() return {} end }, {})
end

-- 1. Hook order and the resumed flag on a counting fake screen.
do
    local calls = {}
    local def = {
        title = 'Fake',
        build = function() return {} end,
        on_enter = function(self, resumed)
            calls[#calls + 1] = resumed and 'resume' or 'enter'
            if not resumed then
                self._t = ez.system.set_interval(100, function() end)
            end
        end,
        on_leave = function() calls[#calls + 1] = 'leave' end,
        on_exit = function(self)
            calls[#calls + 1] = 'exit'
            ez.system.cancel_timer(self._t)
        end,
    }
    screen.stack = { overlay() }  -- root
    local base = count(timers)
    local inst = screen.create(def, {})
    screen.push(inst)
    for _ = 1, 3 do screen.push(overlay()); screen.pop() end
    check(count(timers) == base + 1, 'fake: one timer while shown, got '
        .. (count(timers) - base))
    screen.pop()
    check(count(timers) == base, 'fake: timer freed on exit')
    check(table.concat(calls, ',') ==
        'enter,leave,resume,leave,resume,leave,resume,exit',
        'fake: hook order ' .. table.concat(calls, ','))
end

-- 2. Touch gate: only the top screen passes blocked().
do
    local a = screen.create({ build = function() return {} end }, {})
    screen.push(a)
    check(not ti.blocked(a), 'blocked: top screen must not be blocked')
    local d = overlay()
    screen.push(d)
    check(ti.blocked(a), 'blocked: covered screen must be blocked')
    check(not ti.blocked(d), 'blocked: overlay is top')
    screen.pop(); screen.pop()
end

-- build() is not under test and loops forever on the permissive stubs.
local function no_build(def)
    local copy = {}
    for k, v in pairs(def) do copy[k] = v end
    copy.build = function() return {} end
    return copy
end

-- 3. Real screens: live timers and subscriptions must not grow across
-- overlay push/pop cycles, and must all be gone after exit.
local screens = {
    'screens.games.snake', 'screens.games.tetris', 'screens.games.minesweeper',
    'screens.games.solitaire', 'screens.games.sudoku', 'screens.games.breakout',
    'screens.tools.logs', 'screens.tools.touch_test', 'screens.tools.ptt',
    'screens.tools.notifications', 'screens.tools.packet_sniffer',
    'screens.tools.channel_sniffer', 'screens.tools.coverage_walk',
    'screens.tools.wifi_test', 'screens.tools.http_test',
    'screens.tools.signal_test', 'screens.settings.dev_ota',
    'screens.tools.lockscreen', 'screens.apps.editor',
    'screens.menu',
}
for _, path in ipairs(screens) do
    local ok, def = pcall(require, path)
    if not ok then
        print('LOAD FAIL ' .. path .. ': ' .. tostring(def)); failed = failed + 1
    else
        local t0, s0 = count(timers), count(subs)
        local inst = screen.create(no_build(def), {})
        local ok2, err = pcall(function()
            screen.push(inst)
            local t1, s1 = count(timers), count(subs)
            for _ = 1, 3 do screen.push(overlay()); screen.pop() end
            if path == 'screens.tools.lockscreen' then
                -- One-shot tick chain: fire every pending timer once;
                -- only the current chain may re-arm.
                local pending = timers; timers = {}
                for _, fn in pairs(pending) do fn() end
                t1 = 1
            end
            check(count(timers) <= t1 and count(subs) <= s1, path
                .. ': resume stacked timers/subs (' .. t1 .. '/' .. s1 .. ' -> '
                .. count(timers) .. '/' .. count(subs) .. ')')
            screen.pop()
        end)
        if not ok2 then
            print('ERROR ' .. path .. ': ' .. tostring(err)); failed = failed + 1
            screen.stack = { screen.stack[1] }
        end
        -- Lockscreen's one-shot tick timer is self-retiring, not leaked.
        if path ~= 'screens.tools.lockscreen' then
            check(count(subs) == s0, path .. ': subscriptions left after exit')
            check(count(timers) == t0, path .. ': timers left after exit')
        end
        timers = {}; subs = {}
    end
end

-- 4. Snake: the game survives an overlay and does not tick while covered.
do
    local def = require('screens.games.snake')
    local inst = screen.create(no_build(def), {})
    screen.push(inst)
    inst._state.tick = 5  -- a game in progress (new_game resets it to 0)
    local tid = inst._timer
    screen.push(overlay())
    check(inst._timer == nil, 'snake: tick must stop while covered')
    screen.pop()
    check(inst._timer ~= nil and inst._timer ~= tid, 'snake: tick restarted on resume')
    check(inst._state.tick == 5, 'snake: game restarted on resume')
    screen.pop()
end

-- 5. A covered minesweeper ignores taps that belong to the overlay.
do
    local def = require('screens.games.minesweeper')
    local inst = screen.create(no_build(def), {})
    screen.push(inst)
    local hits = 0
    -- Count calls that make it past the gate via the screen invalidate
    -- the handlers perform first.
    local inv = screen.invalidate
    screen.invalidate = function() hits = hits + 1 end
    screen.push(overlay())
    post('touch/tap', { x = 10, y = 30 })
    check(hits == 0, 'minesweeper: tap reached a covered board')
    screen.pop()
    post('touch/tap', { x = 10, y = 30 })
    check(hits > 0, 'minesweeper: tap must reach the top board')
    screen.invalidate = inv
    screen.pop()
end

-- 4. Push and pop forget a touch gesture in progress (issue #481), so a
-- finger lifted after the stack changed cannot tap the new screen.
do
    local resets = 0
    local orig = ti.reset_gesture
    ti.reset_gesture = function() resets = resets + 1; orig() end
    screen.stack = { overlay() }
    screen.push(overlay())
    check(resets == 1, 'gesture reset on push, got ' .. resets)
    screen.pop()
    check(resets == 2, 'gesture reset on pop, got ' .. resets)
    ti.reset_gesture = orig
end

assert(failed == 0, failed .. ' lifecycle check(s) failed')
print('screen lifecycle tests passed')
