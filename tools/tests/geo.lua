-- Host test for lua/util/geo.lua: run `lua tools/tests/geo.lua` from the repo root.
package.path = 'lua/?.lua;' .. package.path
local geo = require('util.geo')
local function near(a, b, e, what)
    assert(math.abs(a - b) <= e, (what or '') .. ': ' .. tostring(a) .. ' vs ' .. tostring(b))
end

-- Distance: one degree of longitude on the equator, Amsterdam -> Utrecht,
-- antipodes, identical points.
near(geo.distance({lat=0,lon=0},{lat=0,lon=1}), 111195, 2, 'equator')
near(geo.distance({lat=52.3676,lon=4.9041},{lat=52.0907,lon=5.1214}), 34300, 300, 'ams-utr')
near(geo.distance({lat=0,lon=0},{lat=0,lon=180}), math.pi*geo.EARTH_R, 50, 'antipode')
near(geo.distance({lat=10,lon=10},{lat=10,lon=10}), 0, 0.01, 'same')
near(geo.distance({lat=0,lon=179.5},{lat=0,lon=-179.5}), 111195, 2, 'antimeridian')
-- Short hops stay accurate enough for walking (32-bit floats on device).
near(geo.distance({lat=52,lon=5},{lat=52.0001,lon=5}), 11.1, 0.5, 'short')

-- Bearings: cardinal directions and a known diagonal.
near(geo.bearing({lat=0,lon=0},{lat=1,lon=0}), 0, 0.01, 'north')
near(geo.bearing({lat=0,lon=0},{lat=0,lon=1}), 90, 0.01, 'east')
near(geo.bearing({lat=1,lon=0},{lat=0,lon=0}), 180, 0.01, 'south')
near(geo.bearing({lat=0,lon=1},{lat=0,lon=0}), 270, 0.01, 'west')
near(geo.bearing({lat=52.3676,lon=4.9041},{lat=52.0907,lon=5.1214}), 153, 1.5, 'ams-utr')
near(geo.bearing({lat=0,lon=179.5},{lat=0,lon=-179.5}), 90, 0.01, 'antimeridian')

-- Relative arrow angle, positive = turn right.
near(geo.relative(90, 0), 90, 0)
near(geo.relative(10, 350), 20, 0)
near(geo.relative(350, 10), -20, 0)
near(geo.relative(180, 0), 180, 0)
near(geo.relative(0, 0), 0, 0)

-- Course over ground: needs >= MIN_COG_DIST metres within MAX_COG_GAP ms.
local a = {lat=52, lon=5, t=0}
assert(geo.course_from_fixes(nil, a) == nil)
assert(geo.course_from_fixes(a, {lat=52.00005, lon=5, t=5000}) == nil, 'jitter ignored')
near(geo.course_from_fixes(a, {lat=52.0003, lon=5, t=5000}), 0, 0.5, 'cog north')
near(geo.course_from_fixes(a, {lat=52, lon=5.0005, t=5000}), 90, 0.5, 'cog east')
assert(geo.course_from_fixes(a, {lat=52.0003, lon=5, t=60000}) == nil, 'too old')
assert(geo.course_from_fixes(a, {lat=52.0003, lon=5, t=0}) == nil, 'no time passed')

-- Formatting (ASCII only).
assert(geo.cardinal(0) == 'N' and geo.cardinal(44) == 'NE' and geo.cardinal(359) == 'N')
assert(geo.cardinal(180) == 'S' and geo.cardinal(-90) == 'W')
assert(geo.format_distance(7.6) == '8 m')
assert(geo.format_distance(999.4) == '999 m')
assert(geo.format_distance(1250) == '1.25 km')
assert(geo.format_distance(12440) == '12.4 km')
assert(geo.format_distance(153400) == '153 km')
assert(geo.format_bearing(45) == '045 NE')
assert(geo.format_bearing(359.7) == '000 N')
assert(geo.format_duration(42) == '42 s')
assert(geo.format_duration(720) == '12 min')
assert(geo.format_duration(3*3600+5*60) == '3 h 05 min')
assert(geo.format_turn(5) == 'Ahead')
assert(geo.format_turn(-40) == 'Turn left 40 deg')
assert(geo.format_turn(175) == 'Behind you')
for _, s in ipairs({geo.format_distance(1e6), geo.format_bearing(200), geo.format_turn(90)}) do
    assert(not s:find('[^ -~]'), 'non-ASCII: ' .. s)
end
print('geo tests passed')
