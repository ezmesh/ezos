-- Straight-line navigation; no routing or magnetic compass.
local M = {}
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
--- Calculate spherical distance and bearing from p to dest (defaults to current target).
--- @param motion Optional {valid, speed, course}; speed in km/h, course in degrees. Turn/ETA require valid motion at >=3 km/h.
--- @return {distance=meters, bearing=degrees, turn=degrees or nil, eta=seconds or nil}, or nil, error for missing destination/stale fix.
--- @function solution(p, motion, dest)
function M.solution(p, motion, dest)
    dest = dest or target
    if not dest then return nil, 'Choose a destination' end
    if not M.fresh(p) then return nil, 'Waiting for fresh GPS fix' end
    local r = math.pi / 180
    local a, b, dl = p.lat*r, dest.lat*r, (dest.lon-p.lon)*r
    local h = math.sin((b-a)/2)^2 + math.cos(a)*math.cos(b)*math.sin(dl/2)^2
    local distance = 6371000 * 2 * math.asin(math.sqrt(math.max(0, math.min(1,h))))
    local bearing = (math.atan(math.sin(dl)*math.cos(b), math.cos(a)*math.sin(b)-math.sin(a)*math.cos(b)*math.cos(dl))/r+360)%360
    local speed = motion and motion.speed
    local course = motion and motion.course
    local moving = motion and motion.valid == true and type(speed)=='number' and speed >= 3 and speed < 1000
        and type(course)=='number' and course >= 0 and course <= 360
    return {distance=distance, bearing=bearing,
        turn=moving and ((bearing-course+180)%360-180) or nil,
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
