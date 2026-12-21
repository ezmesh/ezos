-- Host test for lua/services/power_profiles.lua: run
-- `lua tools/tests/power_profiles.lua` from the repo root.
package.path = 'lua/?.lua;' .. package.path
local P = require('services.power_profiles')

local function eq(a, b, what)
    if a ~= b then error((what or '') .. ': ' .. tostring(a) .. ' ~= ' .. tostring(b), 2) end
end

local function store()
    local t = {}
    return t, function(k, d) local v = t[k]; if v == nil then return d end; return v end,
              function(k, v) t[k] = v end
end

-- Untouched device (all defaults) matches no profile.
local t, get, set = store()
eq(P.detect(get), 'custom', 'defaults are custom')

-- Every profile round-trips through apply/detect and records its id.
for _, p in ipairs(P.PROFILES) do
    t, get, set = store()
    assert(P.apply(p.id, set))
    eq(P.detect(get), p.id, 'detect ' .. p.id)
    eq(t[P.PREF], p.id, 'stored id ' .. p.id)
end

-- Switching profiles overwrites every bundled key.
t, get, set = store()
P.apply('saver', set); P.apply('performance', set)
eq(P.detect(get), 'performance', 'switch')

-- One changed setting makes it Custom, restoring it matches again.
t, get, set = store()
P.apply('balanced', set)
t.screen_bright = 141
eq(P.detect(get), 'custom', 'brightness changed')
t.screen_bright = 140
eq(P.detect(get), 'balanced', 'restored')

-- NVS type variants: numbers read back as strings, booleans as bools.
t.screen_bright = '140'; t.light_sleep = true; t.wall_anim = 1
eq(P.detect(get), 'balanced', 'type normalisation')

-- Unknown id is refused without writes.
t, get, set = store()
local ok, err = P.apply('turbo', set)
eq(ok, nil, 'unknown refused'); eq(next(t), nil, 'no writes')

-- Bundles cover the same keys, all with a default, keys <= 15 chars,
-- ASCII names / descriptions short enough for one line at normal size.
for _, p in ipairs(P.PROFILES) do
    for k in pairs(P.PREF_DEFAULTS) do assert(p.prefs[k] ~= nil, p.id .. ' missing ' .. k) end
    for k in pairs(p.prefs) do
        assert(P.PREF_DEFAULTS[k] ~= nil, k .. ' has no default')
        assert(#k <= 15, k .. ' too long')
    end
    assert(not (p.name .. p.desc):find('[^\32-\126]'), p.id .. ' non-ASCII')
    assert(#p.desc <= 64, p.id .. ' desc too long')
end
-- WiFi idle-off is part of the bundle: changing it alone reads Custom.
t, get, set = store()
P.apply('saver', set)
eq(t.wifi_idle_off, 5, 'saver wifi idle')
t.wifi_idle_off = 0
eq(P.detect(get), 'custom', 'wifi idle changed')
t.wifi_idle_off = '5'
eq(P.detect(get), 'saver', 'wifi idle as string')
P.apply('performance', set)
eq(t.wifi_idle_off, 0, 'performance never idles wifi')

eq(P.name('saver'), 'Battery saver', 'name'); eq(P.name('x'), 'Custom', 'custom name')
assert(#P.PREF <= 15)
print('power_profiles: ok')
