-- Run: lua tools/tests/ntp.lua
package.path = 'lua/?.lua;' .. package.path
local prefs, wifi, running, starts, mode = {}, false, false, 0, "normal"
ez = {
    storage = { get_pref = function(k, d) if prefs[k] == nil then return d end return prefs[k] end,
                set_pref = function(k, v) prefs[k] = v end },
    wifi = { is_connected = function() return wifi end },
    ntp = { start = function() starts = starts + 1; running = true end,
            stop = function() running = false end, is_running = function() return running end },
    system = { set_interval = function() return 1 end }, log = function() end,
}
package.loaded['services.power'] = { ntp_allowed = function() return mode ~= "survival" end }
local n = require('services.ntp')
assert(n.is_enabled(), "default on")
prefs.ntp_on = "0"; assert(not n.is_enabled()); prefs.ntp_on = false; assert(not n.is_enabled())
prefs.ntp_on = nil
n.poll_wifi(); assert(starts == 0, "no wifi")
wifi = true; n.poll_wifi(); assert(starts == 1, "start on connect")
n.poll_wifi(); assert(starts == 1, "no duplicate")
wifi = false; n.poll_wifi(); wifi = true; running = true; n.poll_wifi(); assert(starts == 2, "restart on reconnect")
mode = "survival"; running = false; n.poll_wifi(); assert(starts == 2, "survival gate")
mode = "normal"; n.poll_wifi(); assert(starts == 3, "resume after survival")
prefs.ntp_on = "0"; running = false; n.poll_wifi(); assert(starts == 3, "explicit off")
print("ntp ok")
