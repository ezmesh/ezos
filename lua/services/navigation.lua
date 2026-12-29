-- Straight-line navigation; no routing or magnetic compass.
local M = {}
local geo = require('util.geo')
local target
--- Return whether p is a table with finite latitude [-90,90] and longitude [-180,180].
--- @function valid(p)
function M.valid(p)
    return type(p) == 'table' and type(p.lat) == 'number' and type(p.lon) == 'number'
        and p.lat == p.lat and p.lon == p.lon and math.abs(p.lat) <= 90 and math.abs(p.lon) <= 180
end
--- Sanitize s to a printable ASCII label of at most 32 bytes; nil becomes Point.
--- @function name(s)
function M.name(s) return tostring(s or 'Point'):gsub('[^ -~]', '?'):sub(1, 32) end
--- Copy a valid {lat, lon, name?} position into the RAM destination. Return true or nil, error.
--- @function set(p)
function M.set(p)
    if not M.valid(p) then return nil, 'Invalid position' end
    target = {lat=p.lat, lon=p.lon, name=M.name(p.name)}
    return true
end
--- Return the current destination table or nil; treat it as read-only.
--- @function target()
function M.target() return target end
--- Clear the RAM destination.
--- @function stop()
function M.stop() target = nil end
--- Return whether p is valid, p.valid is truthy and age is at most 5000 ms (missing age is treated as zero).
--- @function fresh(p)
function M.fresh(p) return M.valid(p) and p.valid and (p.age or 0) <= 5000 end
--- Classify the fix p: "ok", "none" (no fix yet / GPS off) or "stale" (older than 5 s).
--- @function fix_state(p)
function M.fix_state(p)
    if not (M.valid(p) and p.valid) then return 'none' end
    if (p.age or 0) > 5000 then return 'stale' end
    return 'ok'
end
local last_fix, last_cog
--- How long (ms) a course over ground stays valid after it was measured.
--- @field COG_HOLD
M.COG_HOLD = 10000
--- Calculate distance and bearing from p to dest (defaults to current target).
--- Heading comes from the GPS course at >= 3 km/h; otherwise, when `now`
--- (ms) is given, from course over ground between successive fixes passed
--- to this function (util.geo.course_from_fixes). No heading means no turn.
--- @param motion Optional {valid, speed, course}; speed in km/h, course in degrees.
--- @param now Optional millisecond clock used for course over ground.
--- @return {distance, bearing, heading=deg or nil, heading_src="gps"|"cog"|nil, turn, eta}, or nil, error, fix_state.
--- @function solution(p, motion, dest, now)
function M.solution(p, motion, dest, now)
    dest = dest or target
    if not dest then return nil, 'Choose a destination', 'none' end
    local fs = M.fix_state(p)
    if fs == 'none' then last_fix, last_cog = nil, nil; return nil, 'No GPS fix yet. Go outside with a clear view of the sky.', fs end
    if fs == 'stale' then
        return nil, string.format('GPS fix is %d s old. Waiting for a fresh fix.', (p.age or 0) // 1000), fs
    end
    local distance, bearing = geo.distance(p, dest), geo.bearing(p, dest)
    local speed = motion and motion.speed
    local course = motion and motion.course
    local moving = motion and motion.valid == true and type(speed)=='number' and speed >= 3 and speed < 1000
        and type(course)=='number' and course >= 0 and course <= 360
    local heading, src = moving and course or nil, moving and 'gps' or nil
    if now then
        local cur = {lat=p.lat, lon=p.lon, t=now}
        local cog = geo.course_from_fixes(last_fix, cur)
        if cog then last_cog = {deg=cog, t=now} end
        -- A course is only computed when the anchor moves, so hold it for
        -- COG_HOLD ms; after that a stopped user gets "not moving" again.
        if last_cog and now - last_cog.t > M.COG_HOLD then last_cog = nil end
        if not heading and last_cog then heading, src = last_cog.deg, 'cog' end
        -- Keep the anchor until the user has moved far enough (or it got
        -- too old), so slow walking still accumulates a usable baseline.
        if not last_fix or cog or now - last_fix.t > geo.MAX_COG_GAP then last_fix = cur end
    end
    return {distance=distance, bearing=bearing, heading=heading, heading_src=src,
        turn=heading and geo.relative(bearing, heading) or nil,
        eta=moving and distance/(speed/3.6) or nil}
end
local PATH = '/sd/waypoints-v1.txt'
--- Read up to 100 saved SD waypoints, with backup fallback. Return an array or nil, error.
--- @function waypoints()
function M.waypoints()
    local source = ez.storage.exists(PATH) and PATH or PATH..'.bak'
    if not ez.storage.exists(source) then return {} end
    local raw = ez.storage.read_file(source)
    if not raw then return nil, 'Cannot read waypoints' end
    if #raw > 16384 or raw:sub(1,6) ~= 'EZWP1\n' then return nil, 'Invalid waypoint file' end
    local out = {}
    for line in raw:sub(7):gmatch('[^\n]+') do
        local lat,lon,name = line:match('^([^\t]+)\t([^\t]+)\t(.*)$')
        local p = {lat=tonumber(lat),lon=tonumber(lon),name=M.name(name)}
        if not M.valid(p) or #out >= 100 then return nil, 'Invalid waypoint file' end
        out[#out+1]=p
    end
    return out
end
--- Append position p with name to the SD waypoint file using a staged write and backup. Return true or nil, error.
--- @function save(p, name)
function M.save(p, name)
    if not M.valid(p) then return nil, 'No position to save' end
    local list,err=M.waypoints()
    if not list then return nil,err end
    if #list >= 100 then return nil,'Waypoint limit (100)' end
    list[#list+1]={lat=p.lat,lon=p.lon,name=M.name(name)}
    local lines={'EZWP1'}
    for _,v in ipairs(list) do lines[#lines+1]=string.format('%.6f\t%.6f\t%s',v.lat,v.lon,v.name) end
    local s = ez.storage
    if not s.write_file(PATH..'.tmp',table.concat(lines,'\n')..'\n') then return nil,'Cannot save waypoint on SD' end
    if s.exists(PATH) then
        if s.exists(PATH..'.bak') and not s.remove(PATH..'.bak') then return nil,'Cannot rotate waypoint backup' end
        if not s.rename(PATH,PATH..'.bak') then return nil,'Cannot back up waypoints' end
    end
    if not s.rename(PATH..'.tmp',PATH) then
        if s.exists(PATH..'.bak') then s.rename(PATH..'.bak',PATH) end
        return nil,'Cannot save waypoint on SD'
    end
    if s.exists(PATH..'.bak') then s.remove(PATH..'.bak') end
    return true
end
return M
