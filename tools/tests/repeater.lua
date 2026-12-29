package.path = 'lua/?.lua;' .. package.path
local mode, charging, active = 'off', false, false
ez = { storage = { get_pref = function() return mode end,
set_pref = function(_, v) mode = v; return true end }, system = { is_charging = function() return charging end },
mesh = { repeater = function(v) if v ~= nil then active = v end; return {active=active, relayed=3} end } }
local r = require('services.repeater')
assert(not r.update().active)
assert(not r.set_mode('charging').active)
charging = true; assert(r.update().active)
charging = false; assert(not r.update().active)
assert(r.set_mode('always').active)
assert(not r.set_mode('off').active)
mode = 'invalid'; assert(not r.update().active)
assert(not pcall(r.set_mode, 'invalid'))
-- poll(): applies the policy at most once per second.
mode = 'always'; active = false
r.poll(5000); assert(active, 'first poll applies')
active = false
r.poll(5500); assert(not active, 'second poll inside the same second does nothing')
r.poll(6000); assert(active, 'poll after one second applies again')
r.set_mode('off')
print('repeater policy tests passed')
