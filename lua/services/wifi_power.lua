-- WiFi idle power-off.
--
-- While the WiFi radio is on the loop pacer never enters light sleep
-- (src/loop_pacer.cpp counts it as ls_wifi), which makes WiFi the
-- largest drain left once the screen is off. With pref `wifi_idle_off`
-- set to N minutes, this service turns the radio off (ez.wifi.set_power
-- (false); the saved SSID / password stay) after N minutes in which no
-- code held a network claim, and reconnects to the saved network when
-- something needs it again.
--
-- Network users take a claim with need(tag) and drop it with
-- release(tag). Claims are a set keyed by tag, so calling need() twice
-- with the same tag is harmless. need() only powers WiFi back on when
-- this service turned it off: a radio the user switched off or never
-- configured stays off. The idle countdown restarts on every need() /
-- release(), so "N minutes" always means N minutes after the last user.
--
-- The radio also stays on while ESP-NOW is active, the soft AP is up (file transfer
-- sender), the WiFi remote control is enabled, or the dev OTA server
-- runs; those manage their own sockets and have no claim API.

local M = {}

M.PREF = "wifi_idle_off"
M.CHOICES = { 0, 2, 5, 15, 30, 60 }   -- minutes; 0 = never

local CHECK_MS = 30000

local needs = {}            -- tag -> true
local last_activity = 0     -- millis of the last need/release
local idle_off = false      -- true while WiFi is off because of us
local timer = nil

--- Idle minutes before WiFi is turned off; 0 = never.
--- @function minutes()
function M.minutes()
    local v = tonumber(ez.storage.get_pref(M.PREF, 0)) or 0
    if v < 0 then v = 0 end
    return math.floor(v)
end

--- Store the idle timeout (minutes, 0 = never) and restart the countdown.
--- @function set_minutes(min)
function M.set_minutes(min)
    min = math.max(0, math.floor(tonumber(min) or 0))
    ez.storage.set_pref(M.PREF, min)
    last_activity = ez.system.millis()
end

--- Short label for a minutes value ("Never", "5 min").
--- @function label(min)
function M.label(min)
    min = tonumber(min) or 0
    if min <= 0 then return "Never" end
    return tostring(min) .. " min"
end

--- True while WiFi is off because the idle timeout fired.
--- @function is_idle_off()
function M.is_idle_off() return idle_off end

local function saved_ssid()
    local s = ez.storage.get_pref("wifi_ssid", "")
    if s == nil or s == "" then return nil end
    return s
end

local function connected()
    return ez.wifi and ez.wifi.is_connected and ez.wifi.is_connected() or false
end

local function resume()
    if not idle_off then return end
    idle_off = false
    local ssid = saved_ssid()
    if not (ssid and ez.wifi and ez.wifi.connect) then return end
    ez.log("[wifi_power] reconnecting to " .. ssid)
    if ez.wifi.set_power then ez.wifi.set_power(true) end
    ez.wifi.connect(ssid, ez.storage.get_pref("wifi_password", ""))
    if ez.bus and ez.bus.post then ez.bus.post("wifi/idle_resumed", {}) end
end

--- Claim the network under `tag`. Reconnects if WiFi was idled off.
--- Returns true when WiFi is connected right now.
--- @function need(tag)
function M.need(tag)
    needs[tag or "?"] = true
    last_activity = ez.system.millis()
    resume()
    return connected()
end

--- Drop the claim `tag`; the idle countdown restarts from now.
--- @function release(tag)
function M.release(tag)
    needs[tag or "?"] = nil
    last_activity = ez.system.millis()
end

--- Restart the idle countdown without taking a claim.
--- @function touch()
function M.touch()
    last_activity = ez.system.millis()
end

--- Claim the network and call cb(true) once connected, or cb(false)
--- after timeout_ms (default 20 s). The claim stays held either way;
--- the caller releases it when done.
--- @function when_connected(tag, cb, timeout_ms)
function M.when_connected(tag, cb, timeout_ms)
    if M.need(tag) then cb(true); return end
    local deadline = ez.system.millis() + (timeout_ms or 20000)
    local function poll()
        if connected() then cb(true); return end
        if ez.system.millis() >= deadline then cb(false); return end
        ez.system.set_timer(1000, poll)
    end
    ez.system.set_timer(1000, poll)
end

-- Something without a claim API keeps the radio busy.
local function busy()
    if next(needs) then return true end
    -- ESP-NOW (services/local_link) runs on this radio and powers it
    -- down itself when done.
    if ez.espnow and ez.espnow.is_active() then return true end
    if ez.wifi.is_ap_active and ez.wifi.is_ap_active() then return true end
    if ez.remote and ez.remote.wifi_active and ez.remote.wifi_active() then
        return true
    end
    if ez.ota and ez.ota.dev_server_status then
        local ok, st = pcall(ez.ota.dev_server_status)
        if ok and type(st) == "table" and st.running then return true end
    end
    return false
end

local function check()
    local min = M.minutes()
    if min <= 0 or idle_off then return end
    if not (ez.wifi and ez.wifi.is_enabled and ez.wifi.is_enabled()) then
        return
    end
    if busy() then return end
    if ez.system.millis() - last_activity < min * 60000 then return end
    ez.log("[wifi_power] idle " .. min .. " min, turning WiFi off")
    idle_off = true
    ez.wifi.set_power(false)
    if ez.bus and ez.bus.post then ez.bus.post("wifi/idle_off", {}) end
end

--- Arm the 30-second idle check. Called once at boot.
--- @function init()
function M.init()
    if timer or not ez.wifi then return end
    last_activity = ez.system.millis()
    timer = ez.system.set_interval(CHECK_MS, check)
end

M._check = check

--- @bus wifi/idle_off
--- Posted after the idle timeout turned WiFi off.
--- @payload {}

--- @bus wifi/idle_resumed
--- Posted when need() starts reconnecting after an idle power-off.
--- @payload {}

--- @pref wifi_idle_off
--- Minutes without a network user before WiFi is turned off; 0 = never.

return M
