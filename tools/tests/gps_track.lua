-- Run from the repository root: lua tools/tests/gps_track.lua
package.path = 'lua/?.lua;' .. package.path
-- Expected distance is computed in floats: (count-1)*6371000 overflows a
-- 32-bit integer. Distances are summed in the interpreter's float type: LUA_32BITS (the
-- firmware) accumulates in single precision, so allow a relative error
-- there and require near-exact sums with doubles.
local TOL = (string.pack("n", 0):len() == 4) and 1e-3 or 0
package.loaded['services.gps'] = {}
local data, fail
local header = 'EZTRK1' .. string.pack('<BBI4B', 1, 0, 1000, 0)
ez = { storage = {
    exists = function() return true end,
    file_size = function() return #data end,
    read_bytes = function(_, offset, length)
        assert(length <= 1048576)
        assert(length <= 256 * 13)
        if fail and offset >= 13 then return nil end
        return data:sub(offset + 1, offset + length)
    end,
} }
local track = require('services.gps_track')
for _, count in ipairs({0, 1, 2, 1024, 1025, 80659, 80660}) do
    local records = {}
    for i = 1, count do
        records[i] = string.pack('<I2i4i4i2B', math.min(i, 65535),
            0, i % 2, -10, 15)
    end
    local body = table.concat(records)
    for _, tail in ipairs({'', 'partial'}) do
        data = header .. body .. tail
        local loaded = assert(track.load('test'))
        local stats = assert(track.stats('test'))
        assert(#loaded.points <= 1024)
        assert(stats.count == count)
        if count > 0 then
            assert(loaded.points[1].ts_unix == 1001)
            assert(loaded.points[#loaded.points].ts_unix == 1000 + math.min(count, 65535))
            assert(loaded.points[1].alt == -10 and loaded.points[1].hdop == 1.5)
            assert(stats.duration_s == math.min(count, 65535) - 1)
            local expected = (count - 1.0) * 6371000.0 * math.pi / 180 / 1e6
            assert(math.abs(stats.total_m - expected) < 0.00001 + expected * TOL, stats.total_m .. " vs " .. expected)
        else
            assert(#loaded.points == 0 and stats.duration_s == 0)
        end
    end
end
fail = true
assert(track.load('test') == nil)
assert(track.stats('test') == nil)
print('gps_track tests passed')
