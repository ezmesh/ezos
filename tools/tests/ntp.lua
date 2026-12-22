-- Run: lua tools/tests/ntp.lua
package.path = 'lua/?.lua;' .. package.path
local prefs, wifi, running, starts, mode, handler = {}, false, false, 0, "normal", nil
ez = {
    storage = { get_pref = function(k, d) if prefs[k] == nil then return d end return prefs[k] end,
                set_pref = function(k, v) prefs[k] = v end },
    wifi = { is_connected = function() return wifi end },
    ntp = { start = function() starts = starts + 1; running = true end,
            stop = function() running = false end, is_running = function() return running end },
    bus = { subscribe = function(t, fn) assert(t == "wifi/connected"); handler = fn end },
    log = function() end,
}
package.loaded['services.power'] = { ntp_allowed = function() return mode ~= "survival" end }
local n = require('services.ntp')
assert(n.is_enabled(), "default on")
prefs.ntp_on = "0"; assert(not n.is_enabled()); prefs.ntp_on = false; assert(not n.is_enabled())
prefs.ntp_on = nil
n.watch_wifi(); n.watch_wifi(); assert(handler and starts == 0, "no wifi yet")
wifi = true; handler(); assert(starts == 1, "start on connect")
mode = "survival"; handler(); assert(starts == 1, "survival gate")
mode = "normal"; prefs.ntp_on = "0"; handler(); assert(starts == 1, "explicit off")
print("ntp ok")
