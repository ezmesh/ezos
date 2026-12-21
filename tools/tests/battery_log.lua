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
local u = blog.parse(table.concat({ blog.COLUMNS,
    '0,0,100,4300,1,0,80,1', '0,60,100,4300,1,0,80,1', '0,120,99,4150,0,0,80,0',
    '0,180,98,4100,0,0,80,0' }, '\n'))
assert(blog.unplug_index(u.rows) == 3)
assert(blog.unplug_index(log.rows) == nil)  -- no usb column: last row still charging
u.rows[4].usb = 1
assert(blog.unplug_index(u.rows) == nil)
assert(blog.unplug_index({}) == 1)

-- A clock past 2038 makes os.time() throw on 32-bit Lua builds; start()
-- runs inside boot and must treat that clock as unset instead of failing.
local written = {}
ez.storage = {
    is_sd_available = function() return true end,
    mkdir = function() end,
    list_dir = function() return { { name = 'n3-abc.csv' } } end,
    append_file = function(path, text) written[#written + 1] = path; return true end,
    get_pref = function(_, d) return d end,
}
ez.system = {
    millis = function() return 5000 end,
    get_firmware_info = function() return { version = '1', build_sha = 'abcdef0123' } end,
    set_interval = function() return 1 end,
    cancel_timer = function() end,
}
package.loaded['ezui.screen'] = { idle_stage = 0 }
package.loaded['services.power'] = {}
local real_time = os.time
os.time = function() error('time result cannot be represented in this installation') end
blog.start()
os.time = real_time
assert(blog.current_path() == '/sd/batlog/n4-abcdef0.csv', blog.current_path())
assert(blog.status().rows == 1)
blog.stop()
print('battery_log: ok')
