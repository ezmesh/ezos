-- Pure great-circle helpers for point navigation (issue #263): distance,
-- initial bearing, course over ground from two fixes, the arrow angle
-- relative to the direction of travel, and ASCII formatting. No ez.*
-- calls, so tools/tests/geo.lua runs it on the host.
--
-- Positions are tables {lat, lon} in decimal degrees. Fixes used for
-- course over ground also carry `t`, a timestamp in milliseconds.
-- Firmware Lua uses 32-bit floats; results are good to about a metre.
local M = {}

M.EARTH_R = 6371000         -- mean Earth radius, metres
M.MIN_COG_DIST = 15         -- metres between fixes before their course is trusted
M.MAX_COG_GAP = 30000       -- ms; fixes further apart describe an old movement

local RAD = math.pi / 180

--- Great-circle distance in metres between a and b (haversine).
--- @function distance(a, b)
function M.distance(a, b)
    local p1, p2 = a.lat * RAD, b.lat * RAD
    local dp, dl = p2 - p1, (b.lon - a.lon) * RAD
    local h = math.sin(dp / 2) ^ 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2) ^ 2
    h = math.max(0, math.min(1, h))
    return 2 * M.EARTH_R * math.asin(math.sqrt(h))
end

--- Initial bearing from a to b in degrees clockwise from true north, [0, 360).
--- @function bearing(a, b)
function M.bearing(a, b)
    local p1, p2 = a.lat * RAD, b.lat * RAD
    local dl = (b.lon - a.lon) * RAD
    local y = math.sin(dl) * math.cos(p2)
    local x = math.cos(p1) * math.sin(p2) - math.sin(p1) * math.cos(p2) * math.cos(dl)
    return (math.atan(y, x) / RAD + 360) % 360
end

--- Signed turn from heading to bearing in degrees, (-180, 180]; positive is right.
--- @function relative(bearing, heading)
function M.relative(bearing, heading)
    local d = (bearing - heading) % 360
    if d > 180 then d = d - 360 end
    return d
end

--- Course over ground from two timed fixes, or nil when the movement is
--- too short (GPS jitter) or the fixes are too far apart in time.
--- @function course_from_fixes(prev, cur)
function M.course_from_fixes(prev, cur)
    if not (prev and cur and prev.t and cur.t) then return nil end
    local dt = cur.t - prev.t
    if dt <= 0 or dt > M.MAX_COG_GAP then return nil end
    if M.distance(prev, cur) < M.MIN_COG_DIST then return nil end
    return M.bearing(prev, cur)
end

local POINTS = { "N", "NE", "E", "SE", "S", "SW", "W", "NW" }

--- Eight-point compass name for a bearing in degrees.
--- @function cardinal(deg)
function M.cardinal(deg)
    return POINTS[math.floor(((deg % 360) + 22.5) / 45) % 8 + 1]
end

--- Distance as short ASCII: "8 m", "950 m", "1.25 km", "12.4 km", "153 km".
--- @function format_distance(m)
function M.format_distance(m)
    if m < 1000 then return string.format("%d m", math.floor(m + 0.5)) end
    local km = m / 1000
    if km < 10 then return string.format("%.2f km", km) end
    if km < 100 then return string.format("%.1f km", km) end
    return string.format("%d km", math.floor(km + 0.5))
end

--- Bearing as ASCII "045 NE" (zero-padded degrees plus compass point).
--- @function format_bearing(deg)
function M.format_bearing(deg)
    local d = math.floor(deg + 0.5) % 360
    return string.format("%03d %s", d, M.cardinal(d))
end

--- Duration in seconds as "45 s", "12 min" or "3 h 05 min".
--- @function format_duration(s)
function M.format_duration(s)
    s = math.floor(s + 0.5)
    if s < 60 then return s .. " s" end
    local mins = math.floor(s / 60 + 0.5)
    if mins < 60 then return mins .. " min" end
    return string.format("%d h %02d min", mins // 60, mins % 60)
end

--- Turn instruction for a relative angle: "Ahead", "Turn right 40 deg", "Behind you".
--- @function format_turn(rel)
function M.format_turn(rel)
    local a = math.floor(math.abs(rel) + 0.5)
    if a <= 10 then return "Ahead" end
    if a >= 170 then return "Behind you" end
    return string.format("Turn %s %d deg", rel > 0 and "right" or "left", a)
end

return M
