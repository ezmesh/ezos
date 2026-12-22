-- Host test for services/home_feeds (issue #267): record decoding and the
-- request / rate-limit / cache path against a fake home_node.
package.path = 'lua/?.lua;' .. package.path
local files, posts, reqs, ms = {}, {}, {}, 0
local reply
ez = {
    storage = { read_file = function(p) return files[p] end,
                write_file = function(p, d) files[p] = d; return true end },
    system = { millis = function() return ms end },
    bus = { post = function(t, v) posts[#posts + 1] = t end },
    wifi = { is_connected = function() return false end },
    gps = { get_location = function() return { valid = true, lat = 52.0961, lon = 5.1449 } end },
}
package.loaded['services.home_node'] = {
    ST_OK = 0,
    get_nodes = function() return { { ip = nil } } end,
    request = function(text, cb) reqs[#reqs + 1] = text; cb(reply[1], reply[2]) end,
}
local f = require('services.home_feeds')

-- Same bytes the C++ encoder produces (tools/tests/home_link/test_feed_wx.cpp).
local rec = string.pack('<BI4I4Bi2i2', 1, 1797934000, 1797933600, 2, 521, -44)
    .. string.pack('<i1BBB', 7, 3, 0, 12) .. string.pack('<i1BBB', -128, 255, 255, 255)
local d = assert(f.decode_wx(rec))
assert(d.fetched == 1797934000 and d.lat == 52.1 and d.lon == -4.4 and #d.hours == 2)
assert(d.hours[1].temp == 7 and d.hours[1].wind == 12 and d.hours[1].precip == 0)
assert(d.hours[2].temp == nil and d.hours[2].code == nil and d.hours[2].time == 1797937200)
assert(f.decode_wx(rec:sub(1, -2)) == nil and f.decode_wx('') == nil)
assert(f.wmo_label(61) == 'Light rain' and f.wmo_label(nil) == '?')

local res
reply = { 0, rec }
f.refresh_wx(function(ok, m) res = m end)
assert(res == 'updated' and reqs[1] == 'feed wx 0' and files['/fs/feed_wx.bin'] == rec)
assert(posts[1] == 'home_feeds/changed')
-- Mesh rate limit, then a forced ask passes `since`; empty = unchanged.
ms = 60000
f.refresh_wx(function(ok, m) res = m end)
assert(res == 'skipped' and #reqs == 1)
reply = { 0, '' }
f.refresh_wx(function(ok, m) res = m end, { force = true })
assert(res == 'unchanged' and reqs[2] == 'feed wx 1797934000')
-- Location is rounded to 0.1 degree before it leaves the device.
f.set_location_from_gps(function(ok) assert(ok) end)
assert(reqs[3] == 'wx loc 52.1 5.1', reqs[3])
print('home_feeds tests passed')
