-- Run: lua tools/tests/power_off.lua
-- services.power_off.run() must not stop or save anything while
-- ez.system.power_off_blocker() reports a reason (OTA in progress), and
-- must surface a refusal from ez.system.power_off() itself.
package.path = 'lua/?.lua;' .. package.path

local blocker, off_calls, track_stops, posts, cpp_refusal
ez = {
    system = {
        power_off_blocker = function() return blocker end,
        power_off = function()
            off_calls = off_calls + 1
            if cpp_refusal then return false, cpp_refusal end
        end,
    },
    log = function() end,
}
package.loaded['services.gps_track'] = {
    is_active = function() return true end,
    stop = function() track_stops = track_stops + 1 end,
}
package.loaded['services.notifications'] = {
    post = function(o) posts[#posts + 1] = o; return 1 end,
}
package.loaded['services.ui_restore'] = { clear = function() end }
package.loaded['services.log_persist'] = { flush = function() end }

local function reset(b, r)
    blocker, cpp_refusal = b, r
    off_calls, track_stops, posts = 0, 0, {}
end
local po = require('services.power_off')

-- Blocked: nothing stopped, power_off never called, user told.
reset("update in progress")
local ok, why = po.run()
assert(ok == false and why == "update in progress")
assert(off_calls == 0 and track_stops == 0 and #posts == 1)
assert(posts[1].source == "power")

-- Clear: state saved, then the binding is called.
reset(nil)
assert(po.run() == nil)
assert(off_calls == 1 and track_stops == 1 and #posts == 0)

-- The binding refuses (OTA started between the check and the call).
reset(nil, "update in progress")
ok, why = po.run({ wake_seconds = 5 })
assert(ok == false and why == "update in progress" and off_calls == 1 and #posts == 1)

-- Older firmware without power_off_blocker: goes straight through.
reset(nil); ez.system.power_off_blocker = nil
po.run(); assert(off_calls == 1)
print("power_off: ok")
