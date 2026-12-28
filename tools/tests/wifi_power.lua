-- Host test for the modem-sleep policy in lua/services/wifi_power.lua: run
-- `lua tools/tests/wifi_power.lua` from the repo root.
package.path = 'lua/?.lua;' .. package.path

local function eq(a, b, what)
    if a ~= b then error((what or '') .. ': ' .. tostring(a) .. ' ~= ' .. tostring(b), 2) end
end

-- Fake device: a clock, one-shot / repeating timers, prefs and a WiFi
-- radio that records what the service asks of it.
local now = 0
local timers, next_id = {}, 1
local prefs, writes = { wifi_ssid = 'net', wifi_password = 'x' }, 0
local wifi = { connected = true, enabled = true, ps = nil, ps_calls = 0,
               probes = 0, reachable = true, reconnects = 0, remote = false }
local posted = {}

_G.ez = {
    log = function() end,
    system = {
        millis = function() return now end,
        set_timer = function(ms, fn)
            timers[next_id] = { at = now + ms, fn = fn }
            next_id = next_id + 1
            return next_id - 1
        end,
        set_interval = function(ms, fn)
            timers[next_id] = { at = now + ms, fn = fn, every = ms }
            next_id = next_id + 1
            return next_id - 1
        end,
        cancel_timer = function(id) timers[id] = nil end,
    },
    storage = {
        get_pref = function(k, d) local v = prefs[k]; if v == nil then return d end; return v end,
        set_pref = function(k, v) prefs[k] = v; writes = writes + 1 end,
        pref_writes = function() return writes end,
    },
    wifi = {
        is_connected = function() return wifi.connected end,
        is_enabled = function() return wifi.enabled end,
        is_ap_active = function() return false end,
        set_power = function(on) wifi.enabled = on; if not on then wifi.connected = false end end,
        connect = function() wifi.connected = true end,
        set_modem_sleep = function(on) wifi.ps = on; wifi.ps_calls = wifi.ps_calls + 1 end,
        gateway_probe_start = function() wifi.probes = wifi.probes + 1; return true end,
        gateway_reachable = function() return wifi.reachable end,
        reconnect = function() wifi.reconnects = wifi.reconnects + 1; return true end,
    },
    remote = { wifi_active = function() return wifi.remote end },
    bus = { post = function(topic) posted[#posted + 1] = topic end },
}

-- Move the clock forward in 100 ms steps, firing due timers in order.
local function advance(ms)
    local target = now + ms
    while now < target do
        now = math.min(target, now + 100)
        local again = true
        while again do
            again = false
            for id, t in pairs(timers) do
                if t.at <= now then
                    if t.every then t.at = t.at + t.every else timers[id] = nil end
                    t.fn()
                    again = true
                    break
                end
            end
        end
    end
end

local wp = require('services.wifi_power')

-- Off by default.
eq(wp.PS_DEFAULT, '0', 'default is off')
eq(wp.modem_sleep_enabled(), false, 'disabled without a stored pref')

-- Pref off: the modem is never asked to doze.
prefs.wifi_modem_slp = '0'
writes = writes + 1
wp.init()
eq(wifi.ps, false, 'awake at init')
advance(120000)
eq(wifi.ps, false, 'pref off: stays awake')
eq(wifi.probes, 0, 'pref off: no gateway probes')

-- Pref on: dozes once the linger after the last activity has passed.
wp.set_modem_sleep(true)
eq(wp.modem_sleep_enabled(), true, 'pref read back')
advance(20000)
eq(wifi.ps, true, 'dozing when idle')
eq(wp.modem_sleeping(), true, 'modem_sleeping()')

-- A claim wakes the modem at once and keeps it awake for as long as held.
wp.need('ota')
eq(wifi.ps, false, 'claim: awake at once')
advance(120000)
eq(wifi.ps, false, 'claim held: still awake')
wp.release('ota')
eq(wifi.ps, false, 'just released: still awake (linger)')
advance(14000)
eq(wifi.ps, false, 'inside the linger')
advance(2000)
eq(wifi.ps, true, 'dozing again after the linger')

-- User input wakes it for a short while, without a claim.
wp.on_input()
eq(wifi.ps, false, 'input: awake at once')
advance(5000)
wp.on_input()                      -- more typing extends the hold
advance(9000)
eq(wifi.ps, false, 'input hold extended')
advance(2000)
eq(wifi.ps, true, 'dozing after the input hold')

-- on_input() while already awake does not touch the radio.
wp.need('x')
local calls = wifi.ps_calls
for _ = 1, 50 do wp.on_input() end
eq(wifi.ps_calls, calls, 'no radio calls for input while awake')
wp.release('x')
advance(20000)
eq(wifi.ps, true, 'dozing')

-- hold(): a LAN request in flight keeps it awake for the given time and
-- does not restart the idle power-off countdown.
prefs.wifi_idle_off = 2
writes = writes + 1
wp.touch()                         -- countdown starts here
advance(60000)
eq(wifi.ps, true, 'dozing before the request')
wp.hold(5000)
eq(wifi.ps, false, 'hold: awake at once')
advance(4000)
eq(wifi.ps, false, 'hold: still awake')
advance(2000)
eq(wifi.ps, true, 'hold over: dozing')
advance(90000)                     -- past 2 min after touch() plus one 30 s check
eq(wifi.enabled, false, 'idle power-off not delayed by hold()')
eq(wp.is_idle_off(), true, 'idle off')
prefs.wifi_idle_off = 0
writes = writes + 1
wp.need('back')                    -- reconnects
eq(wifi.enabled, true, 'resumed')
wp.release('back')
advance(20000)
eq(wifi.ps, true, 'dozing after resume')

-- A busy condition without a claim (WiFi remote control) keeps it awake;
-- the 30 s check notices when it ends.
wifi.remote = true
advance(30000)
eq(wifi.ps, false, 'remote control on: awake')
wifi.remote = false
advance(31000)
eq(wifi.ps, true, 'remote control off: dozing')

-- Link check: one probe a minute while dozing; a gateway that answers
-- leaves everything alone.
local p0 = wifi.probes
advance(180000)
assert(wifi.probes - p0 >= 2 and wifi.probes - p0 <= 4, 'about one probe a minute, got ' .. (wifi.probes - p0))
eq(wifi.reconnects, 0, 'healthy link: no reconnect')
eq(wp.ps_stats().probe_fails, 0, 'healthy link: no failures')

-- Gateway stops answering: two misses in a row reconnect the station and
-- keep the modem awake for a minute.
wifi.reachable = false
advance(90000)
eq(wifi.reconnects, 1, 'stale link: reconnected once')
eq(wifi.ps, false, 'awake while recovering')
eq(posted[#posted], 'wifi/link_stale', 'bus event')
assert(wp.ps_stats().probe_fails >= 2, 'failures counted')
wifi.reachable = true
advance(70000)
eq(wifi.ps, true, 'dozing again after recovery')
local r = wifi.reconnects
advance(180000)
eq(wifi.reconnects, r, 'no further reconnects once the gateway answers')

-- One missed answer followed by a good one does not reconnect.
wifi.reachable = false
local f0 = wp.ps_stats().probe_fails
while wp.ps_stats().probe_fails == f0 do advance(1000) end
wifi.reachable = true
advance(120000)
eq(wifi.reconnects, r, 'single miss: no reconnect')

-- Pref switched off again: awake at once.
wp.set_modem_sleep(false)
eq(wifi.ps, false, 'pref off: awake')
advance(60000)
eq(wifi.ps, false, 'pref off: stays awake')

print('wifi_power: all tests passed')
