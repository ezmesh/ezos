-- Power profiles: named bundles of existing power-related prefs.
--
-- A profile is not a mode of its own. Applying one writes each pref in
-- its bundle through the same setters the Display / Power / GPS settings
-- screens use, so the change takes effect live, then stores the profile
-- id in `pwr_profile`. The active profile is always derived by comparing
-- the current prefs with each bundle (detect()), so changing any single
-- setting afterwards shows "Custom" instead of being silently undone.
--
-- The battery tiers in services.power (frugal / survival) still run on
-- top: they read screen_bright and wall_fps at transition time and scale
-- or clamp from there. DM delivery and radio RX are never touched.
--
-- Pure apart from apply(): detect() and the tables are host-tested in
-- tools/tests/power_profiles.lua.

local M = {}

M.PREF = "pwr_profile"
M.DEFAULT = "balanced"

-- Defaults of every bundled pref, matching prefs_registry.lua and the
-- get_pref fallbacks of the screens that read them. detect() uses these
-- for prefs that were never written.
M.PREF_DEFAULTS = {
    screen_bright  = 200,
    ss_timeout     = 0,
    ss_autodim     = "1",
    ss_bright      = 30,
    disp_off_delay = 5,
    wall_anim      = "1",
    wall_fps       = "8",
    cpu_idle_low   = "1",
    light_sleep    = "1",
    kb_bl_secs     = 10,
    gps_mode       = "demand",
    wifi_idle_off  = 0,
}

-- Order matters: the settings list and onboarding show them in this
-- order. Backlight values are 0..255; the backlight is the largest
-- single consumer left (about 40 mA at 200, see
-- docs/power/measurements-2026-12.md), so brightness and the dim /
-- panel-off timing differ most between profiles.
M.PROFILES = {
    {
        id = "performance",
        name = "Performance",
        desc = "Bright, fast and always awake. Shortest battery life.",
        prefs = {
            screen_bright  = 230,
            ss_timeout     = 600,
            ss_autodim     = "0",
            ss_bright      = 50,
            disp_off_delay = 15,
            wall_anim      = "1",
            wall_fps       = "12",
            cpu_idle_low   = "0",
            light_sleep    = "0",
            kb_bl_secs     = 30,
            gps_mode       = "always",
            wifi_idle_off  = 0,
        },
    },
    {
        id = "balanced",
        name = "Balanced",
        desc = "Medium brightness, dims after 2 min, WiFi off after 15 min idle.",
        prefs = {
            screen_bright  = 140,
            ss_timeout     = 120,
            ss_autodim     = "1",
            ss_bright      = 30,
            disp_off_delay = 2,
            wall_anim      = "1",
            wall_fps       = "8",
            cpu_idle_low   = "1",
            light_sleep    = "1",
            kb_bl_secs     = 10,
            gps_mode       = "demand",
            wifi_idle_off  = 15,
        },
    },
    {
        id = "saver",
        name = "Battery saver",
        desc = "Dim, still wallpaper, WiFi off after 5 min idle. Longest life.",
        prefs = {
            screen_bright  = 90,
            ss_timeout     = 60,
            ss_autodim     = "1",
            ss_bright      = 20,
            disp_off_delay = 1,
            wall_anim      = "0",
            wall_fps       = "4",
            cpu_idle_low   = "1",
            light_sleep    = "1",
            kb_bl_secs     = 5,
            gps_mode       = "demand",
            wifi_idle_off  = 5,
        },
    },
}

M.BY_ID = {}
for _, p in ipairs(M.PROFILES) do M.BY_ID[p.id] = p end

-- Compare a stored pref with a bundle value. NVS returns ints or strings
-- depending on how the pref was written, and booleans written as true /
-- false by older code read back as such, so normalise to strings.
local function norm(v)
    if v == true then return "1" end
    if v == false then return "0" end
    if type(v) == "number" then return tostring(math.floor(v)) end
    return tostring(v)
end

--- Return the id of the profile whose bundle matches every current pref,
--- or "custom". `get(key, default)` reads a pref (ez.storage.get_pref).
--- @function detect(get)
--- @param get pref reader with get(key, default) semantics
--- @return profile id or "custom"
function M.detect(get)
    for _, p in ipairs(M.PROFILES) do
        local match = true
        for key, want in pairs(p.prefs) do
            if norm(get(key, M.PREF_DEFAULTS[key])) ~= norm(want) then
                match = false
                break
            end
        end
        if match then return p.id end
    end
    return "custom"
end

--- Display name for a profile id ("Custom" for anything else).
--- @function name(id)
function M.name(id)
    local p = M.BY_ID[id]
    return p and p.name or "Custom"
end

--- Profile currently in effect on the device.
--- @function current()
function M.current()
    return M.detect(ez.storage.get_pref)
end

--- Write the bundle of profile `id` and make it take effect live.
--- `set` (optional, for host tests) replaces the live side effects with a
--- plain `set(key, value)` writer. Returns true, or nil and an error.
--- @function apply(id, set)
--- @param id performance, balanced or saver
--- @param set optional writer used instead of the live setters
function M.apply(id, set)
    local p = M.BY_ID[id]
    if not p then return nil, "unknown profile" end
    if set then
        for key, v in pairs(p.prefs) do set(key, v) end
        set(M.PREF, id)
        return true
    end

    local st = ez.storage
    local v = p.prefs
    -- Brightness goes through services.power so an active survival
    -- clamp stays in place and the idle ladder's restore level follows.
    local power = require("services.power")
    power.set_user_brightness(v.screen_bright)
    power.set_cpu_idle_low(v.cpu_idle_low == "1")
    power.set_light_sleep(v.light_sleep == "1")

    -- Idle-ladder prefs: ezui.screen re-reads them within a second.
    st.set_pref("ss_timeout", v.ss_timeout)
    st.set_pref("ss_autodim", v.ss_autodim)
    st.set_pref("ss_bright", v.ss_bright)
    st.set_pref("disp_off_delay", v.disp_off_delay)

    -- Desktop reads wall_anim / wall_fps when it is entered.
    st.set_pref("wall_anim", v.wall_anim)
    st.set_pref("wall_fps", v.wall_fps)

    st.set_pref("kb_bl_secs", v.kb_bl_secs)
    local scr = package.loaded["ezui.screen"]
    if scr then scr._kb_off_ms = v.kb_bl_secs * 1000 end

    -- Only the mode: whether GPS is enabled at all stays the user's call.
    st.set_pref("gps_mode", v.gps_mode)
    local gps = package.loaded["services.gps"]
    if gps and gps._apply_prefs then pcall(gps._apply_prefs) end

    -- WiFi idle power-off; the countdown restarts from now.
    require("services.wifi_power").set_minutes(v.wifi_idle_off)

    st.set_pref(M.PREF, id)
    if ez.bus and ez.bus.post then ez.bus.post("power/profile_changed", { profile = id }) end
    return true
end

--- Posted after apply() wrote a profile on the device.
--- @bus power/profile_changed
--- @payload { profile = string }

--- @pref pwr_profile
--- Last applied profile id; the shown profile is derived from the prefs.

return M
