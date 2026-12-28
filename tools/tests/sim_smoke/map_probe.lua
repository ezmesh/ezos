-- Run by demo.sh: opens the Map in the demo world and checks that the
-- bundled Greenwich archive (tools/sim/data/sd/maps) became the default
-- and loaded without error, centred near Greenwich Park. demo.sh then
-- checks the screenshot for drawn tiles. Prints SIM_MAP_OK or
-- SIM_MAP_FAIL=<what>.
local s = require('ezui.screen')
s.push(s.create(require('screens.tools.map_loader'), {}))
ez.system.set_timer(3000, function()
    local fails = {}
    local function check(ok, what) if not ok then fails[#fails + 1] = what end end
    local def = ez.storage.get_pref(require('util.map_prefs').DEFAULT_KEY, '')
    check(def == '/sd/maps/greenwich.tdmap', 'default=' .. def .. ' size='
        .. tostring(ez.storage.file_size('/sd/maps/greenwich.tdmap')))
    local st = (s.peek() or {})._state or {}
    check(st.archive ~= nil, 'archive not loaded')
    check(st.error == nil, 'error=' .. tostring(st.error))
    check(type(st.center_lat) == 'number' and math.abs(st.center_lat - 51.477) < 0.02, 'not on Greenwich')
    if #fails == 0 then print('SIM_MAP_OK') else print('SIM_MAP_FAIL=' .. table.concat(fails, ', ')) end
end)
