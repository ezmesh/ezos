-- Run: lua tools/tests/battery_log.lua
package.path = 'lua/?.lua;' .. package.path
ez = { storage = {}, system = {} }
local blog = require('services.battery_log')
local log = blog.parse(table.concat({
    '# ezos-batlog v1', '# label=B desk', '# sha=abc1234',
    blog.COLUMNS,
    '0,10,95,4100,0,0,80',
    '1766300000,70,94,,1,3,',
    'garbage', '',
}, '\n'))
assert(log.info.label == 'B desk' and log.info.sha == 'abc1234')
assert(#log.rows == 2, #log.rows)
assert(log.rows[1].pct == 95 and log.rows[1].mv == 4100 and log.rows[1].mhz == 80)
assert(log.rows[2].mv == nil and log.rows[2].charging == 1 and log.rows[2].stage == 3)
print('battery_log: ok')
