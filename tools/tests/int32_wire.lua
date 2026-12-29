-- Run from the repository root: tools/bin/lua32 tools/tests/int32_wire.lua
-- 32-bit field encoders must produce the same bytes on the device's
-- 32-bit integers as on 64-bit Lua. The old `v + 0x100000000` sign fix
-- was a no-op on the device (the literal wraps to 0); string.pack with a
-- 32-bit mask is correct on both.
package.path = 'lua/?.lua;' .. package.path
ez = {
    crypto = {
        hex_to_bytes = function(h) return (h:gsub('..', function(x) return string.char(tonumber(x, 16)) end)) end,
        sha256 = function(s) return s:sub(33) .. string.rep('\0', 32) end,  -- exposes the packed timestamp
    },
    storage = { get_pref = function(_, d) return d end, set_pref = function() end },
    bus = { subscribe = function() end, post = function() end },
    system = { millis = function() return 0 end, get_time_unix = function() return 0 end },
}
local ok, rx = pcall(require, 'services.reactions')
assert(ok, rx)
local pub = string.rep('00', 32)
local cases = {
    { 0, '\0\0\0\0' },
    { 1767000000, string.pack('<I4', 1767000000) },
    { -1, '\255\255\255\255' },
    { 0xFFFFFFFF, '\255\255\255\255' },     -- -1 on 32-bit, 2^32-1 on 64-bit
    { 0x80000000, '\0\0\0\128' },           -- first second after 2038-01-19
}
for _, c in ipairs(cases) do
    local h = rx.compute_msg_hash(pub, c[1], '')
    assert(h == c[2], ('timestamp %s packed as %q'):format(c[1], h))
end
-- Signed decode used by the share/track/map readers.
assert(string.unpack('<i4', '\255\255\255\255') == -1)
assert(string.unpack('<i4', '\0\0\0\128') == -2147483648)
print('int32_wire: ok')
