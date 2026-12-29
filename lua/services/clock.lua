-- Background timers, daily local-time alarms and a monotonic stopwatch.
local M = {}
local alarms, timers, laps = {}, {}, {}
local next_id, elapsed, last_ms, remainder = 1, 0, nil, 0
local running, started = false, false
local total, watch_ms = 0, 0
local function now()
    local ms = ez.system.millis()
    if last_ms then
        -- Subtraction wraps as an integer on the 32-bit device VM; the
        -- mask makes host Lua behave the same at unsigned wrap. (A float
        -- modulo by 4294967296 is inexact in the device's single-precision
        -- floats.)
        local delta = (ms - last_ms) & 0xFFFFFFFF
        if running then
            watch_ms = watch_ms + delta
            total = total + watch_ms // 1000
            watch_ms = watch_ms % 1000
        end
        remainder = remainder + delta
        elapsed = elapsed + remainder // 1000
        remainder = remainder % 1000
    end
    last_ms = ms
    return elapsed
end
local function integer(v, lo, hi)
    return type(v) == "number" and v == math.floor(v) and v >= lo and v <= hi
end
local function save()
    local rows = { "1" }
    for _, a in ipairs(alarms) do
        rows[#rows + 1] = string.format("%d,%d,%d", a.minute, a.enabled and 1 or 0, a.day)
    end
    return ez.storage.set_pref("clock_alarms", table.concat(rows, ";"))
end
--- Return whether clock alerts respect quiet hours (default false).
--- @function respect_dnd()
function M.respect_dnd() return ez.storage.get_pref("clock_dnd", "0") == "1" end
--- Persist boolean v as clock_dnd; return storage success.
--- @function set_respect_dnd(v)
function M.set_respect_dnd(v)
    return ez.storage.set_pref("clock_dnd", v and "1" or "0")
end
local function fire(title)
    local n = require("services.notifications")
    local respect = M.respect_dnd()
    local id = n.post({ title = title, body = "Open Notifications to dismiss",
        source = "clock", sticky = true, bypass_dnd = not respect })
    if id and not (respect and n.dnd_active()) then
        ez.audio.play_tone(880, 1500)
    end
end
--- Advance elapsed time, fire due timers and deliver daily alarms once per date. Called every 250 ms while a timer runs, else every second.
--- @function tick()
function M.tick()
    local ms = now()
    for i = #timers, 1, -1 do
        if ms > timers[i].due or (ms == timers[i].due and remainder >= timers[i].fraction) then
            local id = timers[i].id
            table.remove(timers, i)
            fire("Timer " .. id .. " finished")
        end
    end
    local t = ez.system.get_time()
    if not t or not t.year or t.year < 2020 then return end
    local day = t.year * 10000 + t.month * 100 + t.day
    local minute = t.hour * 60 + t.minute
    for _, a in ipairs(alarms) do
        if a.enabled and minute == a.minute and day > a.day then
            local previous = a.day
            a.day = day
            if save() then
                fire("Alarm " .. M.hhmm(a.minute))
            else
                a.day = previous
                ez.log("[Clock] Cannot persist alarm delivery")
            end
        end
    end
end
--- Load saved daily alarms and start one 250 ms timer. Repeated calls are harmless.
--- @function init()
function M.init()
    if started then return end
    local raw = ez.storage.get_pref("clock_alarms", "1")
    if type(raw) == "string" and (raw == "1" or raw:sub(1, 2) == "1;") then
        for m, enabled, day in raw:gmatch(";(%d+),([01]),(%d+)") do
            m, day = tonumber(m), tonumber(day)
            if #alarms < 8 and integer(m, 0, 1439) and integer(day, 0, 99991231) then
                alarms[#alarms + 1] = { minute = m, enabled = enabled == "1", day = day }
            end
        end
    end
    now()
    -- 250 ms while a countdown runs (sub-second finish), otherwise once a
    -- second, which is enough for minute alarms and saves loop wakes.
    local function schedule()
        -- The 1 s tick is aligned to the whole-second timer grid (third
        -- argument) so it shares its wake with the other slow timers.
        local fast = #timers > 0
        ez.system.set_timer(fast and 250 or 1000, function()
            M.tick()
            schedule()
        end, not fast)
    end
    schedule()
    started = true
end
--- Format minutes since midnight m as HH:MM.
--- @function hhmm(m)
function M.hhmm(m) return string.format("%02d:%02d", m // 60, m % 60) end
--- Format elapsed seconds s as HH:MM:SS.
--- @function format(s)
function M.format(s)
    s = math.floor(s)
    return string.format("%02d:%02d:%02d", s // 3600, s // 60 % 60, s % 60)
end
--- Start a RAM-only countdown of 1-86400 seconds; maximum eight timers. Return id or nil, error.
--- @function add_timer(seconds)
function M.add_timer(seconds)
    if not integer(seconds, 1, 86400) then return nil, "Use 1-86400 seconds" end
    if #timers >= 8 then return nil, "Maximum 8 timers" end
    local id = next_id
    next_id = next_id + 1
    local due = now() + seconds
    timers[#timers + 1] = { id = id, due = due, fraction = remainder }
    return id
end
--- Remove the timer with id; return true if found, otherwise nil.
--- @function cancel_timer(id)
function M.cancel_timer(id)
    for i, t in ipairs(timers) do
        if t.id == id then table.remove(timers, i); return true end
    end
end
--- Return a snapshot array of {id, remaining} with remaining seconds.
--- @function timers()
function M.timers()
    local out, ms = {}, now()
    for _, t in ipairs(timers) do
        out[#out + 1] = { id = t.id, remaining = math.max(0, t.due - ms + (t.fraction > remainder and 1 or 0)) }
    end
    return out
end
--- Return a snapshot array of {minute, enabled} daily local-time alarms.
--- @function alarms()
function M.alarms()
    local out = {}
    for i, a in ipairs(alarms) do
        out[i] = { minute = a.minute, enabled = a.enabled }
    end
    return out
end
--- Persist an enabled alarm for minute 0-1439; maximum eight alarms. Return true or nil, error.
--- @function add_alarm(minute)
function M.add_alarm(minute)
    if not integer(minute, 0, 1439) then return nil, "Use HH:MM (00:00-23:59)" end
    if #alarms >= 8 then return nil, "Maximum 8 alarms" end
    alarms[#alarms + 1] = { minute = minute, enabled = true, day = 0 }
    if not save() then table.remove(alarms); return nil, "Could not save alarm" end
    return true
end
--- Toggle alarm at one-based index i. Roll back on storage failure; return true or nil, error.
--- @function toggle_alarm(i)
function M.toggle_alarm(i)
    local a = alarms[i]
    if not a then return nil, "Alarm not found" end
    a.enabled = not a.enabled
    if not save() then a.enabled = not a.enabled; return nil, "Could not save alarm" end
    return true
end
--- Remove alarm at one-based index i. Roll back on storage failure; return true or nil, error.
--- @function remove_alarm(i)
function M.remove_alarm(i)
    local a = table.remove(alarms, i)
    if not a then return nil, "Alarm not found" end
    if not save() then table.insert(alarms, i, a); return nil, "Could not save alarm" end
    return true
end
--- Return elapsed whole seconds, running boolean and the cumulative lap array.
--- @function stopwatch()
function M.stopwatch()
    now()
    return total, running, laps
end
--- Toggle stopwatch running state after accounting for elapsed time.
--- @function start_stop()
function M.start_stop()
    now()
    running = not running
end
--- Reset stopwatch elapsed time and laps; does not remove timers or alarms.
--- @function reset()
function M.reset()
    now()
    total, watch_ms, laps = 0, 0, {}
end
--- Record the current elapsed seconds as a cumulative lap (maximum 32); return success or nil, error.
--- @function lap()
function M.lap()
    if not running then return nil, "Start stopwatch first" end
    if #laps >= 32 then return nil, "Maximum 32 laps" end
    laps[#laps + 1] = M.stopwatch()
    return true
end

--- @pref clock_alarms
--- String default 1; versioned minute,enabled,last_date records, maximum eight.

--- @pref clock_dnd
--- String 0/1, default 0; respect quiet hours for clock alerts.

return M
