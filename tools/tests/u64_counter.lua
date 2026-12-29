-- Run from the repository root: tools/bin/lua32 tools/tests/u64_counter.lua
-- Issue #447: the home-node admin counter is 8 bytes on the wire but Lua
-- integers are 32-bit on the device. Checks util.u64 and the counter
-- logic in services.home_node under both integer widths.
package.path = 'lua/?.lua;' .. package.path
local u64 = require('util.u64')

local function eq(a, b, msg)
    if a ~= b then error((msg or '') .. ': expected ' .. tostring(b) .. ', got ' .. tostring(a), 2) end
end

-- Arithmetic and carries.
eq(u64.to_hex(u64.add_small(u64.new(0, 0xFFFFFFFF), 1)), '0000000100000000', 'carry')
eq(u64.to_hex(u64.add_small(u64.new(0, 0x7FFFFFFF), 1)), '0000000080000000', 'int32 max + 1')
eq(u64.to_hex(u64.mul_u32(1767000000, 1000)), '0000019b69684600', 'ms timestamp')
-- 2^32-1 seconds (year 2106) times 1000.
eq(u64.to_hex(u64.mul_u32(0xFFFFFFFF, 1000)), '000003e7fffffc18', 'max u32 * 1000')
eq(u64.cmp(u64.new(0, 0x80000000), u64.new(0, 0x7FFFFFFF)), 1, 'unsigned compare low')
eq(u64.cmp(u64.new(1, 0), u64.new(0, 0xFFFFFFFF)), 1, 'unsigned compare high')
eq(u64.to_hex(u64.from_hex('ffffffffffffffff')), 'ffffffffffffffff', 'hex round trip')
eq(u64.from_hex('xyz'), nil, 'bad hex')
local c = u64.new(0x0102, 0x80000003)
eq(u64.pack_le(c), '\3\0\0\128\2\1\0\0', 'pack layout')
eq(u64.to_hex(u64.unpack_le(u64.pack_le(c))), u64.to_hex(c), 'unpack')
eq(u64.to_hex(u64.unpack_le('\255\255\255\255\255\255\255\255')), 'ffffffffffffffff', 'unpack all ones')

-- services.home_node counters.
local prefs, now = {}, 0
ez = {
    storage = {
        get_pref = function(k, d) local v = prefs[k]; if v == nil then return d end; return v end,
        set_pref = function(k, v) prefs[k] = v end,
        remove_pref = function(k) prefs[k] = nil end,
    },
    system = { get_time_unix = function() return now end, millis = function() return 0 end },
}
local hn = require('services.home_node')
local pub = string.rep('ab', 32)
local key = 'hc_abababab'

-- No clock: plain increment from zero.
eq(u64.to_hex(hn._next_counter(pub)), '0000000000000001', 'first')
eq(prefs[key], '0000000000000001', 'stored as hex')
-- Clock set: floor at unix ms, which overflowed 32 bits before the fix.
now = 1767000000
eq(u64.to_hex(hn._next_counter(pub)), '0000019b69684600', 'clock floor')
eq(u64.to_hex(hn._next_counter(pub)), '0000019b69684601', 'increments above floor')
-- Legacy decimal prefs, including a wrapped negative value: read as the
-- low 32 bits unsigned, which is what string.pack("<I8") put on the wire.
now = 0
prefs[key] = '-5'
eq(u64.to_hex(hn._next_counter(pub)), '00000000fffffffc', 'legacy negative')
prefs[key] = '2147483647'
eq(u64.to_hex(hn._next_counter(pub)), '0000000080000000', 'legacy int32 max')
-- Resync: the node reports its last counter; at_least is above it even
-- when the high half is set.
local last = u64.unpack_le('\255\255\255\255\5\0\0\0')
eq(u64.to_hex(hn._next_counter(pub, u64.add_small(last, 1))), '0000000600000000', 'resync')
-- After 2038 get_time_unix() goes negative on 32-bit Lua; still a floor.
now = 0x80000000
prefs[key] = nil
eq(u64.to_hex(hn._next_counter(pub)), u64.to_hex(u64.mul_u32(0x80000000, 1000)), 'post-2038 floor')
eq(u64.to_hex(u64.mul_u32(0x80000000, 1000)), '000001f400000000', 'post-2038 value')
print('u64_counter: ok')
