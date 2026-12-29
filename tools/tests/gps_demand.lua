-- Host test for lua/util/gps_demand.lua (issue #327): run
-- `lua tools/tests/gps_demand.lua` from the repo root.
package.path = 'lua/?.lua;' .. package.path
local D = require('util.gps_demand')

local function eq(a, b, what)
    if a ~= b then error((what or '') .. ': ' .. tostring(a) .. ' ~= ' .. tostring(b), 2) end
end

-- Boot: powered, nothing wants it -> grace, then off.
local d = D.new()
eq(d:tick(0), true, 'boot powered')
eq(d:state(), 'grace', 'boot grace')
eq(d:tick(29999), true, 'still in grace')
local on, changed = d:tick(30000)
eq(on, false, 'off after grace'); eq(changed, true, 'changed')
eq(d:state(), 'off', 'state off')

-- Acquire powers up at once; release keeps it for the grace period.
d:acquire('map', 40000)
on, changed = d:tick(40000)
eq(on, true, 'acquire on'); eq(changed, true, 'acquire changed')
d:release('map')
eq(d:tick(41000), true, 'grace after release')
-- Re-acquire within grace cancels the power-down (screen hop).
d:acquire('nav', 50000)
eq(d:tick(50000), true, 'hop keeps on')
d:release('nav')
eq(d:tick(60000), true, 'grace restarted at release')
eq(d:tick(89999), true, 'grace not done')
eq(d:tick(90000), false, 'grace done')

-- Ref-count by tag: two holders, power stays until both release.
d:acquire('a', 100000); d:acquire('b', 100000)
d:tick(100000)
d:release('a')
eq(d:tick(200000), true, 'b still holds')
d:release('b'); d:release('b') -- double release is harmless
d:tick(200000)
eq(d:tick(230000), false, 'both released')

-- Timed hold (duty cycle): expires by itself.
d:acquire('clock', 300000, { kind = 'background', timeout_ms = 120000 })
eq(d:tick(300000), true, 'duty on')
eq(d:tick(419999), true, 'duty window')
eq(d:holding('clock'), true, 'still held')
d:tick(420000)
eq(d:holding('clock'), false, 'expired')
eq(d:tick(449999), true, 'grace after expiry')
eq(d:tick(450000), false, 'off after expiry')

-- Mode always: on with no holds; off: never, and powers down at once.
d:set_mode('always')
eq(d:tick(500000), true, 'always on')
d:set_mode('off')
d:acquire('map', 500001)
eq(d:tick(500001), false, 'off ignores holds, no grace')
d:release('map')

-- SOS overrides master off and survival.
d:set_tier('survival')
d:acquire('sos', 600000, { kind = 'sos' })
eq(d:tick(600000), true, 'sos overrides off')
d:release('sos')
eq(d:tick(600000), false, 'off again, no grace in off mode')

-- Survival: background holds ignored, user holds count, grace 0,
-- always demoted to demand.
d:set_mode('always')
eq(d:tick(700000), false, 'survival demotes always')
d:acquire('clock', 700000, { kind = 'background' })
eq(d:tick(700000), false, 'survival ignores background')
d:acquire('track', 700000)
eq(d:tick(700000), true, 'survival allows user')
d:release('track')
eq(d:tick(700000), false, 'survival grace 0')
d:release('clock')

-- Frugal: 10 s grace; background holds count again.
d:set_tier('frugal'); d:set_mode('demand')
d:acquire('clock', 800000, { kind = 'background' })
eq(d:tick(800000), true, 'frugal background')
d:release('clock')
eq(d:tick(800000), true, 'frugal grace starts')
eq(d:tick(809999), true, 'frugal grace')
eq(d:tick(810000), false, 'frugal grace done')

-- Invalid inputs fall back to safe defaults.
d:set_mode('bogus'); eq(d.mode, 'demand', 'bad mode')
d:set_tier('bogus'); eq(d.tier, 'normal', 'bad tier')
d:acquire('x', 0, { kind = 'weird' }); eq(d.holds.x.kind, 'user', 'bad kind')
eq(table.concat(d:tags(), ','), 'x:user', 'tags')

-- Integer wrap: a hold started just before maxinteger expires after it.
local w = D.new({ powered = false })
local near = math.maxinteger - 1000
w:acquire('t', near, { timeout_ms = 5000 })
eq(w:tick(near), true, 'wrap on')
eq(w:tick(near + 4000), true, 'wrap within')
w:tick(near + 5000)
eq(w:holding('t'), false, 'wrap expired')

print('gps_demand: ok')
