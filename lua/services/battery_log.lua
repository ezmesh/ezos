-- Battery logger: one CSV line per minute to /sd/batlog/ so discharge runs
-- of different firmware builds can be compared (tools/battery/plot_batlog.py
-- plots them; Settings -> Power -> Battery log shows them on-device).
--
-- File: /sd/batlog/<run>-<sha>.csv where <run> is the unix time the log
-- started, or "n<N>" (next free number) when the clock is unset.
-- Format (v1):
--   # ezos-batlog v1                 magic line
--   # key=value                      build / run info (label, version, sha,
--                                    brightness, prefs that affect power)
--   unix,uptime_s,pct,mv,charging,stage,cpu_mhz,usb
--   <one row per sample>
-- unix is 0 when the clock is unset; uptime_s always counts from boot.
-- stage is screen.idle_stage (0 on, 1 dim, 2 screensaver, 3 panel off).
-- usb is 1 while a USB host is connected (ez.system.usb_connected), empty
-- on firmware without that binding. M.unplug_index() finds where the
-- battery-only part of a run starts.
--
-- Every row is a separate ez.storage.append_file() call, which opens,
-- writes and closes the file, so a dying battery loses at most the row
-- being written. The service uses a plain interval timer and never takes
-- a wakelock, so it does not change how the device idles.

local M = {}

M.DIR         = "/sd/batlog"
M.INTERVAL_MS = 60000
M.COLUMNS     = "unix,uptime_s,pct,mv,charging,stage,cpu_mhz,usb"

local PREF_ON    = "bat_log"
local PREF_LABEL = "bat_label"

local state = {
    timer = nil,
    path  = nil,    -- current file, chosen on the first successful write
    rows  = 0,
    error = nil,
}

-- os.time() throws when the clock is past what a 32-bit lua_Integer
-- holds (2038), so a bogus clock counts as unset instead of failing.
local function clock_set()
    local ok, t = pcall(os.time)
    return ok and t >= 1577836800  -- 2020-01-01
end

local function ascii(s)
    return (tostring(s or ""):gsub("[^ -~]", "?"))
end

local function build_info()
    local ok, info = pcall(ez.system.get_firmware_info)
    if not ok or type(info) ~= "table" then info = {} end
    return info.version or "?", info.build_sha or "unknown"
end

--- @function is_enabled()
function M.is_enabled() return ez.storage.get_pref(PREF_ON, "0") == "1" end

--- @function label()
function M.label() return ascii(ez.storage.get_pref(PREF_LABEL, "")) end

--- Path of the file currently written, or nil.
--- @function current_path()
function M.current_path() return state.path end

--- @function status()
function M.status()
    return { running = state.timer ~= nil, path = state.path,
             rows = state.rows, error = state.error }
end

local function next_run_name(sha)
    if clock_set() then return tostring(os.time()) .. "-" .. sha end
    local max = 0
    local ok, entries = pcall(ez.storage.list_dir, M.DIR)
    if ok and type(entries) == "table" then
        for _, e in ipairs(entries) do
            local n = tonumber((e.name or ""):match("^n(%d+)%-"))
            if n and n > max then max = n end
        end
    end
    return "n" .. (max + 1) .. "-" .. sha
end

-- Effective value of a services.power switch ("1"/"0"), falling back to
-- the raw pref, or "n/a" on firmware whose power service predates it.
local function power_flag(fn, key)
    local ok, power = pcall(require, "services.power")
    if ok and type(power[fn]) == "function" then return power[fn]() and "1" or "0" end
    return tostring(ez.storage.get_pref(key, "n/a"))
end

local function header(version, sha)
    local function pref(k, d) return tostring(ez.storage.get_pref(k, d)) end
    local lines = {
        "# ezos-batlog v1",
        "# label=" .. M.label(),
        "# version=" .. ascii(version),
        "# sha=" .. ascii(sha),
        "# started_unix=" .. (clock_set() and os.time() or 0),
        "# started_uptime_s=" .. (ez.system.millis() // 1000),
        "# brightness=" .. pref("screen_bright", 200),
        "# ss_timeout=" .. pref("ss_timeout", "?"),
        "# cpu_idle_low=" .. power_flag("cpu_idle_low_on", "cpu_idle_low"),
        "# light_sleep=" .. power_flag("light_sleep_on", "light_sleep"),
        "# interval_s=" .. (M.INTERVAL_MS // 1000),
        M.COLUMNS,
    }
    return table.concat(lines, "\n") .. "\n"
end

local function sample_row()
    local sys = ez.system
    local pct = sys.get_battery_percent and sys.get_battery_percent() or ""
    local mv = ""
    if sys.get_battery_mv then
        mv = sys.get_battery_mv()
    elseif sys.get_battery_voltage then
        mv = math.floor(sys.get_battery_voltage() * 1000 + 0.5)
    end
    local chg = (sys.is_charging and sys.is_charging()) and 1 or 0
    local stage = require("ezui.screen").idle_stage or 0
    local mhz = (sys.get_cpu_mhz and sys.get_cpu_mhz())
        or (sys.cpu_freq and sys.cpu_freq()) or ""
    local usb = ""
    if sys.usb_connected then usb = sys.usb_connected() and 1 or 0 end
    return string.format("%d,%d,%s,%s,%d,%d,%s,%s\n",
        clock_set() and os.time() or 0, sys.millis() // 1000,
        tostring(pct), tostring(mv), chg, stage, tostring(mhz), tostring(usb))
end

-- Write one sample. The file (and its header) is created lazily so a
-- missing SD card at boot just delays the start instead of failing it.
local function tick()
    if not ez.storage.is_sd_available() then
        state.error = "No SD card"
        return
    end
    if not state.path then
        ez.storage.mkdir(M.DIR)
        local version, sha = build_info()
        local path = M.DIR .. "/" .. next_run_name(sha:sub(1, 7)) .. ".csv"
        local ok = ez.storage.append_file(path, header(version, sha))
        if not ok then state.error = "Cannot write " .. path; return end
        state.path, state.rows = path, 0
    end
    local ok = ez.storage.append_file(state.path, sample_row())
    if ok then
        state.rows = state.rows + 1
        state.error = nil
    else
        state.error = "Write failed"
    end
end

--- Start logging into a new file (no-op when already running).
--- @function start()
function M.start()
    if state.timer then return end
    state.path, state.rows, state.error = nil, 0, nil
    state.timer = ez.system.set_interval(M.INTERVAL_MS, tick)
    tick()
end

--- @function stop()
function M.stop()
    if state.timer then ez.system.cancel_timer(state.timer) end
    state.timer = nil
end

--- Called from boot.lua: resume logging when the pref is on.
--- @function init()
function M.init()
    if M.is_enabled() then M.start() end
end

--- Persist the toggle and start or stop logging.
--- @function set_enabled(on)
function M.set_enabled(on)
    ez.storage.set_pref(PREF_ON, on and "1" or "0")
    if on then M.start() else M.stop() end
end

--- Set the run label. A running log is restarted so the new label lands
--- in the header of a fresh file.
--- @function set_label(text)
function M.set_label(text)
    ez.storage.set_pref(PREF_LABEL, ascii(text):sub(1, 32))
    if state.timer then M.stop(); M.start() end
end

--- List log files, newest name first: { {name, path, size}, ... }.
--- @function list()
function M.list()
    local out = {}
    local ok, entries = pcall(ez.storage.list_dir, M.DIR)
    if not ok or type(entries) ~= "table" then return out end
    for _, e in ipairs(entries) do
        if not e.is_dir and (e.name or ""):match("%.csv$") then
            out[#out + 1] = { name = e.name, path = M.DIR .. "/" .. e.name,
                              size = e.size or 0 }
        end
    end
    table.sort(out, function(a, b) return a.name > b.name end)
    return out
end

--- Parse a log. Returns { info = {key=value}, rows = { {unix, up, pct,
--- mv, charging, stage, mhz}, ... } } or nil, err. Pure apart from the
--- read, so the host test can call M.parse(text) directly.
--- @function parse(text)
function M.parse(text)
    local info, rows = {}, {}
    for line in tostring(text):gmatch("[^\n]+") do
        local k, v = line:match("^#%s*([%w_]+)=(.*)$")
        if k then
            info[k] = v
        elseif line:match("^%d") then
            local f, i = {}, 0
            for field in (line .. ","):gmatch("([^,]*),") do
                i = i + 1
                f[i] = tonumber(field)  -- empty field -> nil, index still advances
            end
            if f[2] then
                rows[#rows + 1] = { unix = f[1], up = f[2], pct = f[3], mv = f[4],
                                    charging = f[5], stage = f[6], mhz = f[7],
                                    usb = f[8] }
            end
        end
    end
    return { info = info, rows = rows }
end

--- Index of the first row after the device was last on external power:
--- the row after the last one with usb == 1 (or, when no row has a usb
--- value, charging == 1). 1 when the run never was on power; nil when
--- the last row is still on power (not unplugged yet).
--- @function unplug_index(rows)
function M.unplug_index(rows)
    local has_usb = false
    for _, r in ipairs(rows) do if r.usb ~= nil then has_usb = true; break end end
    local key = has_usb and "usb" or "charging"
    local last = 0
    for i, r in ipairs(rows) do if r[key] == 1 then last = i end end
    if last == #rows and last > 0 then return nil end
    return last + 1
end

--- @function read(path)
function M.read(path)
    local text = ez.storage.read_file(path)
    if not text then return nil, "Cannot read " .. tostring(path) end
    return M.parse(text)
end

return M
