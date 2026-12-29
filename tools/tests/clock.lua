-- Run: lua tools/tests/clock.lua
package.path = 'lua/?.lua;' .. package.path
local ms, time, fail, tones, interval = 0, nil, false, 0, nil
local prefs = {}
ez = {
    storage = {
        get_pref = function(k, d) return prefs[k] or d end,
        set_pref = function(k, v) if fail then return false end; prefs[k] = v; return true end,
    },
    system = {
        millis = function() return ms end,
        get_time = function() return time end,
        set_interval = function(_, fn) interval = fn; return 1 end,
        set_timer = function(_, fn) interval = fn; return 1 end,
    },
    audio = { play_tone = function() tones = tones + 1 end },
    bus = { post = function() end }, log = function() end,
}
local n = require('services.notifications')
local function reload()
    package.loaded['services.clock'] = nil
    local c = require('services.clock'); c.init(); return c
end
local c = reload()
assert(interval)
assert(not c.add_timer(0)); assert(not c.add_timer(1.5)); assert(not c.add_timer(86401))
local t1, t2 = assert(c.add_timer(1)), assert(c.add_timer(2))
ms = 1000; interval(); assert(#c.timers() == 1 and tones == 1)
assert(n.list()[1].sticky and not n.list()[1].silent)
interval(); assert(tones == 1)
c.cancel_timer(t2); ms = 2000; interval(); assert(tones == 1)
-- Stopwatch pause/resume, cumulative laps, reset while running.
c.start_stop(); ms = 3500; assert(c.lap()); assert(c.stopwatch() == 1)
c.start_stop(); ms = 8000; assert(c.stopwatch() == 1)
c.start_stop(); ms = 8500; assert(c.stopwatch() == 2)
local _, _, laps = c.stopwatch(); assert(laps[1] == 1)
c.reset(); assert(c.stopwatch() == 0)
-- Millis wrap does not expire timers early or stall the stopwatch.
ms = -296; c = reload(); c.start_stop(); assert(c.add_timer(1))
ms = 704; interval(); assert(c.stopwatch() == 1 and #c.timers() == 0)
-- Fractional start must never make a one-second timer fire early.
ms = 0; c = reload(); ms = 750; assert(c.add_timer(1))
ms = 1000; interval(); assert(#c.timers() == 1)
ms = 1749; interval(); assert(#c.timers() == 1)
ms = 1750; interval(); assert(#c.timers() == 0)
-- Signed 32-bit millis boundary is also safe.
ms = 2147483500; c = reload(); assert(c.add_timer(1))
ms = -2147482796; interval(); assert(#c.timers() == 0)
-- Alarm writes fail transactionally; disabled alarms and unset clock stay quiet.
fail = true; assert(not c.add_alarm(420)); assert(#c.alarms() == 0)
fail = false; assert(c.add_alarm(420)); assert(not c.add_alarm(1440))
local before = tones
interval(); assert(tones == before)
assert(c.toggle_alarm(1))
time = { year = 2026, month = 12, day = 20, hour = 7, minute = 0 }
interval(); assert(tones == before)
assert(c.toggle_alarm(1)); fail = true; interval(); assert(tones == before)
fail = false; interval(); assert(tones == before + 1)
c = reload(); interval(); assert(tones == before + 1)
time.day = 19; interval(); assert(tones == before + 1)
time.day = 21; interval(); assert(tones == before + 2)
fail = true; assert(not c.remove_alarm(1)); assert(#c.alarms() == 1)
assert(not c.toggle_alarm(1)); assert(c.alarms()[1].enabled)
fail = false; assert(c.remove_alarm(1)); c = reload(); assert(#c.alarms() == 0)
-- DND is opt-in for clock alerts; ordinary notifications remain silenced.
prefs.dnd_manual = '1'; ms = 0; c = reload()
assert(c.add_timer(1)); ms = 1000; interval()
assert(not n.list()[1].silent)
local sound_before = tones
assert(c.set_respect_dnd(true)); assert(c.add_timer(1)); ms = 2000; interval()
assert(n.list()[1].silent and tones == sound_before)
n.post({ title = 'Ordinary notification' }); assert(n.list()[1].silent)
-- Bounded lists, independent timers, no mutable alarm snapshots.
for _ = 1, 8 do assert(c.add_timer(10)); assert(c.add_alarm(500)) end
assert(not c.add_timer(10)); assert(not c.add_alarm(500))
c.alarms()[1].enabled = false; assert(c.alarms()[1].enabled)
print('clock: all tests passed')
