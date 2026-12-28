-- Run by demo.sh after the demo world has been up for a few seconds:
-- sends a DM to the demo contact and checks that every kind of demo
-- event reached the firmware. Prints SIM_DEMO_OK or SIM_DEMO_FAIL=<what>.
local dm = require('services.direct_messages')
local ch = require('services.channels')
local fails = {}
local function check(ok, what) if not ok then fails[#fails + 1] = what end end

local nodes = ez.mesh.get_nodes() or {}
check(#nodes >= 10, 'nodes=' .. #nodes)
local jun
for _, n in ipairs(nodes) do if n.name == 'Juniper' then jun = n end end
check(jun ~= nil, 'no Juniper')
check(ch.is_joined('#demo'), 'not on #demo')
check(#(ch.get_history('#demo') or {}) >= 1, 'no #demo message')
local loc = ez.gps.get_location and ez.gps.get_location()
check(loc and loc.lat and math.abs(loc.lat - 51.477) < 0.01, 'no GPS fix')
check(ez.wifi.is_connected(), 'WiFi not connected')
if jun then dm.send(jun.pub_key_hex, 'probe') end

ez.system.set_timer(7000, function()
    local delivered, replied = false, false
    for _, m in ipairs(jun and dm.get_history(jun.pub_key_hex) or {}) do
        if m.text == 'probe' and m.status == 'delivered' then delivered = true end
        if m.text == 'Got it, thanks!' then replied = true end
    end
    check(delivered, 'DM not acknowledged')
    check(replied, 'no DM reply')
    if #fails == 0 then print('SIM_DEMO_OK') else print('SIM_DEMO_FAIL=' .. table.concat(fails, ', ')) end
end)
