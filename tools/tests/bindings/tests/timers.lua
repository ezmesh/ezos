-- ez.system.set_timer / set_interval / cancel_timer, defer() and the
-- processLuaTimers tick (src/lua/bindings/timer_bindings.cpp).
--
-- host.advance(ms) moves the fake clock 1 ms at a time and runs the
-- firmware's update pass after every step, so a callback's firing time can
-- be checked to the millisecond.

local sys = ez.system
local POOL = 32  -- MAX_TIMERS

local function noop() end

-- Returns a callback and the list it appends its firing times to.
local function recorder()
    local fired = {}
    return function() fired[#fired + 1] = host.now() end, fired
end

t.test("one-shot fires once, when its delay has passed", function()
    local cb, fired = recorder()
    local start = host.now()
    sys.set_timer(100, cb)
    host.advance(99)
    t.eq(#fired, 0, "before the delay")
    host.advance(1)
    t.eq(fired, { start + 100 })
    host.advance(1000)
    t.eq(#fired, 1, "a one-shot does not repeat")
end)

t.test("handles are unique across one-shots and intervals", function()
    local seen = {}
    for i = 1, 200 do
        local h = (i % 3 == 0) and sys.set_interval(1000, noop) or sys.set_timer(1000, noop)
        t.eq(math.type(h), "integer")
        t.ok(h ~= 0, "0 is never a handle")
        t.ok(not seen[h], "handle " .. h .. " handed out twice")
        seen[h] = true
        sys.cancel_timer(h)
    end
end)

t.test("a cancelled one-shot does not fire", function()
    local cb, fired = recorder()
    local h = sys.set_timer(50, cb)
    sys.cancel_timer(h)
    host.advance(200)
    t.eq(#fired, 0)
    t.eq(host.due_in(), nil, "no timer left")
end)

-- The PTT regression (f20f848): set_timer returned a counter and
-- cancel_timer took a pool slot, so from the 32nd timer on cancel did
-- nothing and every cancelled one-shot still fired.
t.test("cancel works for more one-shots than the pool has slots", function()
    local cb, fired = recorder()
    for _ = 1, POOL + 8 do
        sys.cancel_timer(sys.set_timer(20, cb))
    end
    host.advance(100)
    t.eq(#fired, 0, "cancelled one-shots that fired")
end)

t.test("a timer re-armed on every frame fires once, after the last frame", function()
    -- PTT holds the floor with one 600 ms timer that every 40 ms audio
    -- frame cancels and sets again.
    local cb, fired = recorder()
    local h
    for _ = 1, 100 do
        if h then sys.cancel_timer(h) end
        h = sys.set_timer(600, cb)
        host.advance(40)
    end
    t.eq(#fired, 0, "fired while frames were still arriving")
    local last_arm = host.now() - 40
    host.advance(1000)
    t.eq(fired, { last_arm + 600 })
end)

t.test("cancelling a one-shot leaves an interval alone", function()
    -- Before the fix the first one-shot's handle (counter 1) equalled the
    -- second timer's handle (slot 1).
    local cb, fired = recorder()
    local a = sys.set_timer(1000, noop)
    local b = sys.set_interval(100, cb)
    t.ok(a ~= b)
    sys.cancel_timer(a)
    host.advance(300)
    t.eq(#fired, 3)
    sys.cancel_timer(b)
end)

t.test("a handle that already fired cancels nothing", function()
    local old = sys.set_timer(10, noop)
    host.advance(10)
    -- The new timer takes the pool slot the fired one had.
    local cb, fired = recorder()
    sys.set_timer(50, cb)
    sys.cancel_timer(old)
    host.advance(50)
    t.eq(#fired, 1)
end)

t.test("a cancelled handle does not cancel the timer that reuses its slot", function()
    local old = sys.set_timer(10, noop)
    sys.cancel_timer(old)
    local cb, fired = recorder()
    local new = sys.set_timer(50, cb)
    t.ok(new ~= old)
    sys.cancel_timer(old)
    sys.cancel_timer(old)
    host.advance(50)
    t.eq(#fired, 1)
end)

t.test("cancel_timer ignores values that are not handles", function()
    local cb, fired = recorder()
    sys.set_timer(10, cb)
    for _, bad in ipairs({ 0, -1, 31, 32, 12345, math.maxinteger, math.mininteger }) do
        -- The first handle of a fresh pool is the one value that may match.
        if bad ~= 1 then sys.cancel_timer(bad) end
    end
    host.advance(10)
    t.eq(#fired, 1)
    t.raises(function() sys.cancel_timer("x") end, "number expected")
    t.raises(function() sys.cancel_timer() end, "Expected 1 arguments")
end)

t.test("interval repeats every period until cancelled", function()
    local cb, fired = recorder()
    local start = host.now()
    local h = sys.set_interval(100, cb)
    host.advance(350)
    t.eq(fired, { start + 100, start + 200, start + 300 })
    sys.cancel_timer(h)
    host.advance(500)
    t.eq(#fired, 3)
end)

t.test("a late interval fires once and restarts its period from then", function()
    -- The loop was busy for 250 ms: no catch-up burst, next shot one full
    -- period after the late one.
    local cb, fired = recorder()
    local start = host.now()
    sys.set_interval(100, cb)
    host.advance(250, 250)
    t.eq(fired, { start + 250 })
    host.advance(99)
    t.eq(#fired, 1)
    host.advance(1)
    t.eq(fired, { start + 250, start + 350 })
end)

t.test("an interval can cancel itself from its own callback", function()
    local count, h = 0, nil
    h = sys.set_interval(50, function()
        count = count + 1
        sys.cancel_timer(h)
    end)
    host.advance(500)
    t.eq(count, 1)
    t.eq(host.due_in(), nil)
end)

t.test("a timer started by a callback that cancelled its own interval survives", function()
    -- The new timer lands in the slot of the interval that is still being
    -- processed. Before the fix the tick then retired "the timer in this
    -- slot" and took the new one with it.
    local cb, fired = recorder()
    local h
    local start = host.now()
    h = sys.set_interval(50, function()
        sys.cancel_timer(h)
        sys.set_timer(30, cb)
    end)
    host.advance(500)
    t.eq(fired, { start + 80 })
end)

t.test("a one-shot that starts an interval from its callback keeps the interval", function()
    -- The one-shot's slot is still marked active while its callback runs,
    -- so the interval gets another slot and must not be retired with it.
    local cb, fired = recorder()
    sys.set_timer(10, function() sys.set_interval(20, cb) end)
    host.advance(100)
    t.eq(#fired, 4)  -- at 30, 50, 70, 90 ms
end)

t.test("a one-shot can cancel itself from its own callback", function()
    local count, h = 0, nil
    h = sys.set_timer(10, function()
        count = count + 1
        sys.cancel_timer(h)
    end)
    host.advance(100)
    t.eq(count, 1)
    -- The pool slot and the callback reference were released exactly once:
    -- the whole pool can be filled again.
    for _ = 1, POOL do sys.set_timer(1000, noop) end
end)

t.test("a callback can cancel a timer that is due in the same pass", function()
    local cb, fired = recorder()
    local victim
    sys.set_timer(10, function() sys.cancel_timer(victim) end)
    victim = sys.set_timer(10, cb)
    host.advance(50)
    t.eq(#fired, 0)
end)

t.test("timers fire in deadline order", function()
    local order = {}
    for _, ms in ipairs({ 30, 10, 20 }) do
        sys.set_timer(ms, function() order[#order + 1] = ms end)
    end
    host.advance(30)
    t.eq(order, { 10, 20, 30 })
end)

t.test("timers due in the same pass fire in the order they were set", function()
    local order = {}
    for i = 1, 5 do
        sys.set_timer(10, function() order[#order + 1] = i end)
    end
    host.advance(10, 10)
    t.eq(order, { 1, 2, 3, 4, 5 })
end)

t.test("the pool holds 32 timers and the 33rd raises", function()
    local handles = {}
    for i = 1, POOL do
        handles[i] = (i % 2 == 0) and sys.set_interval(1000, noop) or sys.set_timer(1000, noop)
    end
    t.raises(function() sys.set_timer(1000, noop) end, "No free timer slots")
    t.raises(function() sys.set_interval(1000, noop) end, "No free timer slots")
    -- One cancel frees exactly one slot.
    sys.cancel_timer(handles[7])
    local cb, fired = recorder()
    sys.set_timer(5, cb)
    t.raises(function() sys.set_timer(1000, noop) end, "No free timer slots")
    host.advance(5)
    t.eq(#fired, 1)
end)

t.test("a fired one-shot frees its slot", function()
    for _ = 1, POOL do sys.set_timer(10, noop) end
    host.advance(10)
    t.eq(host.due_in(), nil)
    for _ = 1, POOL do sys.set_timer(10, noop) end
end)

t.test("an error in a callback is logged and does not stop other timers", function()
    local cb, fired = recorder()
    sys.set_timer(10, function() error("boom") end)
    sys.set_timer(10, cb)
    local bad_runs = 0
    sys.set_interval(10, function()
        bad_runs = bad_runs + 1
        error("again")
    end)
    host.logs()
    host.advance(10)
    t.eq(#fired, 1)
    local logs = table.concat(host.logs(), "")
    t.ok(logs:find("[Lua Timer] Error:", 1, true), "error is logged")
    t.ok(logs:find("boom", 1, true))
    host.advance(20)
    t.eq(bad_runs, 3, "a failing interval keeps running")
end)

t.test("callbacks are released after firing and after cancel", function()
    local weak = setmetatable({}, { __mode = "v" })
    do
        local fired_cb, cancelled_cb, interval_cb = function() end, function() end, function() end
        weak.fired, weak.cancelled, weak.interval = fired_cb, cancelled_cb, interval_cb
        sys.set_timer(10, fired_cb)
        sys.cancel_timer(sys.set_timer(10, cancelled_cb))
        sys.cancel_timer(sys.set_interval(10, interval_cb))
    end
    host.advance(10)
    collectgarbage()
    collectgarbage()
    t.eq(weak.fired, nil, "fired one-shot")
    t.eq(weak.cancelled, nil, "cancelled one-shot")
    t.eq(weak.interval, nil, "cancelled interval")
end)

t.test("argument checks", function()
    t.raises(function() sys.set_interval(9, noop) end, "Interval must be >= 10ms")
    t.raises(function() sys.set_timer(10) end, "Expected 2 arguments")
    t.raises(function() sys.set_timer(10, "x") end, "function expected")
    t.raises(function() sys.set_interval(10, {}) end, "function expected")
    t.raises(function() sys.set_timer("soon", noop) end, "number expected")
    -- None of the rejected calls took a slot.
    for _ = 1, POOL do sys.set_timer(1000, noop) end
end)

t.test("a zero delay fires on the next pass, not inside set_timer", function()
    local cb, fired = recorder()
    sys.set_timer(0, cb)
    t.eq(#fired, 0)
    host.tick()
    t.eq(#fired, 1)
end)

t.test("time until the next timer bounds the loop's idle wait", function()
    t.eq(host.due_in(), nil, "empty pool")
    sys.set_timer(500, noop)
    local h = sys.set_interval(120, noop)
    t.eq(host.due_in(), 120)
    host.advance(100)
    t.eq(host.due_in(), 20)
    sys.cancel_timer(h)
    t.eq(host.due_in(), 400)
    host.set_millis(host.now() + 450)
    t.eq(host.due_in(), 0, "overdue")
end)

t.test("a firing timer tells the loop pacer that Lua did work", function()
    sys.set_timer(10, noop)
    host.advance(9)
    t.eq(host.take_work(), 0)
    host.advance(1)
    t.eq(host.take_work(), 1)
end)

t.test("a timer set in a coroutine fires after the coroutine is collected", function()
    -- The callback must run on the main state, not on the state that
    -- registered it (CLAUDE.md, "Dangling lua_State*").
    local cb, fired = recorder()
    coroutine.wrap(function() sys.set_timer(10, cb) end)()
    collectgarbage()
    collectgarbage()
    host.advance(10)
    t.eq(#fired, 1)
end)

t.test("defer resumes the coroutine on the next pass", function()
    local steps = {}
    local co = coroutine.wrap(function()
        steps[#steps + 1] = "a"
        defer()
        steps[#steps + 1] = "b"
        defer()
        steps[#steps + 1] = "c"
    end)
    co()
    t.eq(steps, { "a" })
    t.eq(host.due_in(), 0, "a deferred coroutine counts as due")
    host.tick()
    t.eq(steps, { "a", "b" })
    host.tick()
    t.eq(steps, { "a", "b", "c" })
    t.eq(host.due_in(), nil)
    t.ok(host.take_work() >= 2)
end)

t.test("defer outside a coroutine raises", function()
    t.raises(defer, "defer() must be called from a coroutine")
end)

t.test("the defer queue holds 16 coroutines", function()
    local resumed = 0
    for _ = 1, 16 do
        coroutine.wrap(function() defer(); resumed = resumed + 1 end)()
    end
    local ok, err = pcall(coroutine.wrap(function() defer() end))
    t.ok(not ok)
    t.ok(tostring(err):find("defer queue full", 1, true))
    host.tick()
    t.eq(resumed, 16)
    -- The queue is empty again.
    coroutine.wrap(function() defer(); resumed = resumed + 1 end)()
    host.tick()
    t.eq(resumed, 17)
end)

t.test("an error in a deferred coroutine is logged", function()
    local after = false
    coroutine.wrap(function() defer(); error("deferred boom") end)()
    coroutine.wrap(function() defer(); after = true end)()
    host.logs()
    host.tick()
    local logs = table.concat(host.logs(), "")
    t.ok(logs:find("[Defer] Coroutine error:", 1, true))
    t.ok(logs:find("deferred boom", 1, true))
    t.ok(after, "the next coroutine still ran")
end)

-- millis() is a uint32_t and wraps to 0 after 49.7 days of uptime.
local NEAR_WRAP = 4294967040  -- 0xFFFFFF00, 256 ms before the wrap

t.test("a one-shot whose deadline is past the millis() wrap waits for it", function()
    host.set_millis(NEAR_WRAP)
    local fired = 0
    ez.system.set_timer(500, function() fired = fired + 1 end)
    host.tick()
    t.eq(fired, 0, "not due straight after arming")
    host.advance(499)
    t.eq(fired, 0, "not due 1 ms early, after the wrap")
    host.advance(1)
    t.eq(fired, 1, "due on time")
end)

t.test("an interval keeps its period across the millis() wrap", function()
    host.set_millis(NEAR_WRAP)
    local fired = 0
    ez.system.set_interval(100, function() fired = fired + 1 end)
    host.advance(1000)
    t.eq(fired, 10)
end)

t.test("a timer armed just before the wrap is still due just after it", function()
    host.set_millis(4294967295)  -- 0xFFFFFFFF
    local fired = 0
    ez.system.set_timer(1, function() fired = fired + 1 end)
    host.tick()
    t.eq(fired, 0)
    host.advance(1)
    t.eq(fired, 1)
end)

-- Slow timers share one wake from light sleep: intervals of a second or
-- more, and one-shots that ask for it, fire on whole seconds of millis().
t.test("intervals of a second or more fire together on whole seconds", function()
    local cb_a, a = recorder()
    local cb_b, b = recorder()
    host.advance((1000 - host.now() % 1000) % 1000 + 130)  -- 130 ms into a second
    local base = host.now() - 130
    local ha = sys.set_interval(1000, cb_a)
    host.advance(370)                                       -- 500 ms into it
    local hb = sys.set_interval(2000, cb_b)
    host.advance(5000)
    -- 1000 ms from +130 is +1130, moved up to +2000; then every 1000.
    t.eq(a, { base + 2000, base + 3000, base + 4000, base + 5000 })
    -- 2000 ms from +500 is +2500, moved up to +3000; then every 2000.
    t.eq(b, { base + 3000, base + 5000 })
    sys.cancel_timer(ha)
    sys.cancel_timer(hb)
end)

t.test("an interval set on a whole second is not delayed", function()
    local cb, fired = recorder()
    host.advance((1000 - host.now() % 1000) % 1000)
    local start = host.now()
    local h = sys.set_interval(3000, cb)
    host.advance(6000)
    t.eq(fired, { start + 3000, start + 6000 })
    sys.cancel_timer(h)
end)

t.test("a late aligned interval fires once and returns to the grid", function()
    local cb, fired = recorder()
    host.advance((1000 - host.now() % 1000) % 1000)
    local start = host.now()
    local h = sys.set_interval(1000, cb)
    host.advance(3400, 3400)  -- the loop was busy for 3.4 s
    t.eq(fired, { start + 3400 }, "no catch-up burst")
    host.advance(1600)
    t.eq(fired, { start + 3400, start + 5000 }, "next shot on a whole second, a full period later")
    sys.cancel_timer(h)
end)

t.test("intervals under a second keep their own phase", function()
    local cb, fired = recorder()
    host.advance((1000 - host.now() % 1000) % 1000 + 130)
    local start = host.now()
    local h = sys.set_interval(999, cb)
    host.advance(2000)
    t.eq(fired, { start + 999, start + 1998 })
    sys.cancel_timer(h)
end)

t.test("an aligned one-shot fires on the next whole second after its delay", function()
    local cb_plain, plain = recorder()
    local cb_al, al = recorder()
    host.advance((1000 - host.now() % 1000) % 1000 + 250)
    local base = host.now() - 250
    sys.set_timer(1000, cb_plain)
    sys.set_timer(1000, cb_al, true)
    sys.set_timer(750, cb_al, true)   -- lands exactly on a second: no delay
    host.advance(3000)
    t.eq(plain, { base + 1250 })
    t.eq(al, { base + 1000, base + 2000 })
end)
