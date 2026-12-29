-- Tile cache keys must stay distinct across zoom levels under the
-- device's 32-bit Lua (issue #444): z * 0x100000000 wrapped to 0 there.
package.path = 'lua/?.lua;' .. package.path
local m = require('services.map_archive')
local key = m._tile_key

local seen, n = {}, 0
for z = 0, 14 do
    local max = (1 << z) - 1
    local xs = { 0, 1, max // 2, max }
    for _, x in ipairs(xs) do
        for _, y in ipairs(xs) do
            local k = key(z, x, y)
            local id = z .. "/" .. x .. "/" .. y
            assert(seen[k] == nil or seen[k] == id,
                ("tile key collision: %s and %s"):format(seen[k] or "?", id))
            seen[k] = id
            n = n + 1
        end
    end
end
-- The case seen on hardware: same x/y at neighbouring zooms.
assert(key(11, 1051, 669) ~= key(12, 1051, 669))
assert(key(10, 1051, 669) ~= key(11, 1051, 669))
-- Deep zooms use the string fallback and stay distinct too.
assert(key(15, 1, 2) ~= key(16, 1, 2))
print(("map tile key tests passed (%d keys)"):format(n))
