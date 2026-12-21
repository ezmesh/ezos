-- services/ntp: NTP server preset list + persistence + boot kickstart.
--
-- The C++ side (ez.ntp.start/stop/is_synced/...) is a thin wrapper
-- over lwIP's SNTP. This module owns the *policy* layer:
--
--   * the list of named server presets,
--   * a Custom slot the user can fill with their own hostname,
--   * the on/off toggle,
--   * the persisted choice (so a reboot resumes whatever the user
--     trusted last),
--   * a WiFi watcher that starts SNTP whenever WiFi connects.
--
-- Settings → Time → NTP server lets the user pick which preset is
-- trusted; the choice persists under `ntp_preset` (12 chars,
-- comfortably under the 15-char NVS cap) and the optional custom
-- host under `ntp_custom`.
--
-- Pref keys used:
--   ntp_on      bool  enabled
--   ntp_preset  str   one of "pool", "google", "cloudflare", "nist",
--                     "windows", "custom"
--   ntp_custom  str   hostname for the "custom" preset
--
-- All keys are <= 15 chars to dodge the silent-NVS-truncation trap
-- documented in ota_bindings.

local ntp = {}

local PREF_ON     = "ntp_on"
local PREF_PRESET = "ntp_preset"
local PREF_CUSTOM = "ntp_custom"

-- The default preset list. Order is the order they appear in the UI;
-- the first entry is the "use the default" choice. Each entry's
-- `host` is the primary, `fallbacks` are fed into ez.ntp.start as the
-- secondary/tertiary so a single dead host doesn't break sync.
ntp.PRESETS = {
    { id = "pool",       label = "pool.ntp.org (default)",
      host = "pool.ntp.org",
      fallbacks = { "0.pool.ntp.org", "1.pool.ntp.org" } },
    { id = "google",     label = "Google",
      host = "time.google.com",
      fallbacks = { "time2.google.com", "time3.google.com" } },
    { id = "cloudflare", label = "Cloudflare",
      host = "time.cloudflare.com",
      fallbacks = {} },
    { id = "nist",       label = "NIST (USA)",
      host = "time.nist.gov",
      fallbacks = {} },
    { id = "windows",    label = "Microsoft",
      host = "time.windows.com",
      fallbacks = {} },
    { id = "custom",     label = "Custom...",
      host = nil,
      fallbacks = {} },
}

--- Return the preset table for the given id, or nil. Cheap lookup --
--- the list is short enough that the linear scan is fine and avoids
--- keeping a separate index map in sync.
--- @function find_preset(id)
function ntp.find_preset(id)
    for _, p in ipairs(ntp.PRESETS) do
        if p.id == id then return p end
    end
    return nil
end

--- Read the persisted enabled flag. Default ON: a device with unset
--- prefs (fresh flash, NVS reset) must get its clock from WiFi without
--- the user hunting for a toggle. An explicit "0"/false/0 still turns
--- it off.
--- @function is_enabled()
function ntp.is_enabled()
    local v = ez.storage.get_pref(PREF_ON, nil)
    if v == nil then return true end
    if type(v) == "boolean" then return v end
    if type(v) == "number"  then return v ~= 0 end
    if type(v) == "string"  then return v == "1" or v == "true" end
    return false
end

--- Persist boolean v. Call start_if_enabled or stop separately to apply it.
--- @function set_enabled(v)
function ntp.set_enabled(v)
    ez.storage.set_pref(PREF_ON, v and true or false)
end

--- Return the saved server preset identifier, default pool.
--- @function get_preset_id()
function ntp.get_preset_id()
    local id = ez.storage.get_pref(PREF_PRESET, "pool")
    if not ntp.find_preset(id) then return "pool" end
    return id
end

--- Persist a known server preset identifier; unknown ids are ignored. Does not restart SNTP.
--- @function set_preset_id(id)
function ntp.set_preset_id(id)
    if not ntp.find_preset(id) then return end
    ez.storage.set_pref(PREF_PRESET, id)
end

--- Return the saved custom NTP host string.
--- @function get_custom_host()
function ntp.get_custom_host()
    local s = ez.storage.get_pref(PREF_CUSTOM, "")
    if type(s) ~= "string" then return "" end
    return s
end

--- Persist host verbatim (nil becomes empty). Does not restart SNTP.
--- @function set_custom_host(host)
function ntp.set_custom_host(host)
    ez.storage.set_pref(PREF_CUSTOM, host or "")
end

--- Resolve the active server list from the persisted preset choice.
--- Returns an array of hostnames suitable for ez.ntp.start(...) -- up
--- to three entries; empty/whitespace fallbacks are dropped. For the
--- "custom" preset we fall back to pool.ntp.org if the user enabled
--- NTP but never typed a hostname; that's friendlier than silently
--- doing nothing.
--- @function resolve_servers()
function ntp.resolve_servers()
    local id = ntp.get_preset_id()
    local preset = ntp.find_preset(id) or ntp.find_preset("pool")
    local out = {}
    if id == "custom" then
        local host = ntp.get_custom_host()
        if host ~= "" then
            out[1] = host
        else
            out[1] = "pool.ntp.org"
        end
    else
        out[1] = preset.host
        if preset.fallbacks then
            for _, f in ipairs(preset.fallbacks) do
                if #out >= 3 then break end
                if f and f ~= "" then out[#out + 1] = f end
            end
        end
    end
    return out
end

--- Start NTP if enabled. Caller is expected to have WiFi already up;
--- ez.ntp.start works without WiFi (lwIP just won't get responses) so
--- it's not strictly an error, but the boot wrapper below polls the
--- WiFi link first to keep the logs clean.
--- @function start_if_enabled()
function ntp.start_if_enabled()
    if not ntp.is_enabled() then return false end
    if not (ez.ntp and ez.ntp.start) then return false end
    local servers = ntp.resolve_servers()
    if not servers[1] then return false end
    ez.ntp.start(table.unpack(servers))
    return true
end

--- Stop SNTP; leaves the enabled preference unchanged.
--- @function stop()
function ntp.stop()
    if ez.ntp and ez.ntp.stop then ez.ntp.stop() end
end

local WATCH_MS = 5000
local watch_id = nil
local was_connected = false

--- True when SNTP may run: enabled by pref and not suppressed by the
--- power policy (survival tier stops NTP).
local function allowed()
    if not ntp.is_enabled() then return false end
    local ok, power = pcall(require, "services.power")
    if ok and power and power.ntp_allowed and not power.ntp_allowed() then
        return false
    end
    return true
end

--- One watcher tick. Starts SNTP on every disconnected -> connected
--- transition (boot, user enabling WiFi, reconnect after a drop) and
--- also when WiFi is already up but SNTP is not running (NTP just got
--- enabled, or survival ended). Starting only on the edge keeps
--- repeated ticks from restarting SNTP and resetting its schedule.
--- @function poll_wifi()
function ntp.poll_wifi()
    local connected = ez.wifi and ez.wifi.is_connected and ez.wifi.is_connected() or false
    local edge = connected and not was_connected
    was_connected = connected
    if not connected or not allowed() then return end
    local running = ez.ntp and ez.ntp.is_running and ez.ntp.is_running()
    if edge or not running then
        if ntp.start_if_enabled() then
            ez.log("[NTP] started (WiFi connected)")
        end
    end
end

--- Begin watching the WiFi link so SNTP starts whenever WiFi connects,
--- not only at boot. Idempotent. Polls because ez.wifi posts no
--- connect event on the bus.
--- @function watch_wifi()
function ntp.watch_wifi()
    if watch_id then return end
    watch_id = ez.system.set_interval(WATCH_MS, ntp.poll_wifi)
    ntp.poll_wifi()
end

--- Boot helper. Called from boot.lua; kept under its old name.
--- @function kick_after_wifi()
function ntp.kick_after_wifi()
    ntp.watch_wifi()
end


--- @pref ntp_on
--- Boolean, default true when unset; enable network time sync.

--- @pref ntp_preset
--- Server preset id, default pool.

--- @pref ntp_custom
--- Custom server hostname; default empty.


--- @field PRESETS
--- Ordered {id, label, host, fallbacks} server descriptors, including custom.

return ntp
