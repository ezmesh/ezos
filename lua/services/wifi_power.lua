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
--
-- WiFi modem sleep (pref `wifi_modem_slp`)
--
-- Until that timeout fires the radio is on with nobody using it. With the
-- pref on, the modem then dozes between the access point's beacons
-- (ez.wifi.set_modem_sleep, WIFI_PS_MIN_MODEM), which takes most of
-- WiFi's idle current away. It is awake at full power (WIFI_PS_NONE):
--   * while a claim is held or one of the busy conditions above applies,
--   * for PS_LINGER_MS after the last need() / release() / touch(),
--   * for the time given to hold(ms): callers that send a request and
--     wait for the answer without a claim (home node LAN requests),
--   * for INPUT_HOLD_MS after a key press or touch (screen.notify_input
--     calls on_input()), so whatever the user starts next finds the
--     radio awake.
-- Modem sleep was off for a long time because it once left the device
-- "connected" to an access point that had dropped it (see the comment at
-- modemSleepWanted in wifi_bindings.cpp). While dozing, link_check()
-- therefore asks the gateway for its ARP address once a minute; two
-- missed answers in a row reconnect the station and keep the modem awake
-- for LINK_RECOVER_MS.

local M = {}

M.PREF = "wifi_idle_off"
M.CHOICES = { 0, 2, 5, 15, 30, 60 }   -- minutes; 0 = never
M.PS_PREF = "wifi_modem_slp"
-- Default of the modem-sleep pref. Off: two 30-minute soaks on two
-- devices (DMs, home node LAN requests, update checks, one link at
-- -80 dBm) showed no hang, no reconnect and no missed gateway probe, but
-- one device restarted once. A dozing modem switches its radio back on
-- for every beacon, and that step allocates memory and aborts when the
-- internal heap has none left; the firmware runs with about 16 KB of it
-- free. With the modem always awake the same shortage only drops a frame.
M.PS_DEFAULT = "0"

local CHECK_MS = 30000
local PS_LINGER_MS = 15000      -- awake this long after a claim change
local INPUT_HOLD_MS = 10000     -- awake this long after user input
local LINK_CHECK_MS = 60000     -- gateway probe period while dozing
local LINK_REPLY_MS = 3000      -- time the gateway gets to answer
local LINK_FAILS = 2            -- missed answers before a reconnect
local LINK_RECOVER_MS = 60000   -- awake this long after a reconnect

local needs = {}            -- tag -> true
local last_activity = 0     -- millis of the last need/release
local idle_off = false      -- true while WiFi is off because of us
local timer = nil

-- Modem sleep state.
local ps_on = nil           -- last value sent to ez.wifi.set_modem_sleep
local ps_pref = nil         -- cached pref ("1" = allowed), nil = not read
local ps_pref_writes = nil  -- ez.storage.pref_writes() when it was read
local hold_until = 0        -- millis until which the modem stays awake
local ps_timer = nil        -- one-shot that re-evaluates at a hold's end
local link_at = 0           -- millis of the last gateway probe
local link_fails = 0
local stats = { probes = 0, probe_fails = 0, reconnects = 0, switches = 0 }

local apply_ps  -- defined below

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
    apply_ps()
    return connected()
end

--- Drop the claim `tag`; the idle countdown restarts from now.
--- @function release(tag)
function M.release(tag)
    needs[tag or "?"] = nil
    last_activity = ez.system.millis()
    apply_ps()
end

--- Restart the idle countdown without taking a claim.
--- @function touch()
function M.touch()
    last_activity = ez.system.millis()
    apply_ps()
end

--- Keep the WiFi modem awake for the next `ms` milliseconds (default
--- 5000) without taking a claim and without restarting the idle
--- power-off countdown. For code that sends a request over the LAN and
--- waits for the answer: awake, the answer is not delayed by a beacon
--- period. Cheap to call on every send.
--- @function hold(ms)
function M.hold(ms)
    local t = ez.system.millis() + (ms or 5000)
    if t - hold_until > 0 then hold_until = t end
    if ps_on ~= false then apply_ps() end
end

--- Called by ezui.screen on every key press and touch: keeps the modem
--- awake for INPUT_HOLD_MS. A table write unless the modem was dozing.
--- @function on_input()
function M.on_input()
    local t = ez.system.millis() + INPUT_HOLD_MS
    if t - hold_until > 0 then hold_until = t end
    if ps_on then apply_ps() end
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

-- Is modem sleep switched on in settings? Read from NVS only after a pref
-- was written (ez.storage.pref_writes), since apply_ps runs often.
local function ps_allowed()
    local writes = ez.storage.pref_writes and ez.storage.pref_writes()
    if ps_pref == nil or writes == nil or writes ~= ps_pref_writes then
        ps_pref = ez.storage.get_pref(M.PS_PREF, M.PS_DEFAULT)
        ps_pref_writes = writes
    end
    return ps_pref == "1"
end

--- True when the modem-sleep pref is on.
--- @function modem_sleep_enabled()
function M.modem_sleep_enabled() return ps_allowed() end

--- Switch the modem-sleep pref and apply it at once.
--- @function set_modem_sleep(on)
function M.set_modem_sleep(on)
    ez.storage.set_pref(M.PS_PREF, on and "1" or "0")
    ps_pref = nil
    apply_ps()
end

--- True while the modem is dozing between beacons.
--- @function modem_sleeping()
function M.modem_sleeping() return ps_on == true end

--- Counters for diagnostics: gateway probes, missed answers, reconnects
--- and switches between awake and dozing.
--- @function ps_stats()
function M.ps_stats()
    return { probes = stats.probes, probe_fails = stats.probe_fails,
             reconnects = stats.reconnects, switches = stats.switches,
             sleeping = ps_on == true }
end

-- Milliseconds the modem still has to stay awake, 0 when it may doze.
local function awake_left(now)
    local left = 0
    local a = last_activity + PS_LINGER_MS - now
    if a > left then left = a end
    local h = hold_until - now
    if h > left then left = h end
    return left
end

apply_ps = function()
    if not (ez.wifi and ez.wifi.set_modem_sleep) then return end
    local now = ez.system.millis()
    local want = false
    local left = 0
    if ps_allowed() and not busy() then
        left = awake_left(now)
        want = left <= 0
    end
    if want ~= ps_on then
        ps_on = want
        stats.switches = stats.switches + 1
        ez.wifi.set_modem_sleep(want)
        if want then
            -- First probe a full period after dozing starts.
            link_at = now
            link_fails = 0
        end
    end
    -- Come back when the current hold runs out. Claims and the busy
    -- conditions have no end time: release() and the 30 s check cover them.
    if left > 0 and not ps_timer then
        ps_timer = ez.system.set_timer(left + 50, function()
            ps_timer = nil
            apply_ps()
        end)
    end
end

-- While dozing and connected: ask the gateway for its ARP address and
-- look for the answer LINK_REPLY_MS later.
local function link_check(now)
    if not (ps_on and connected() and ez.wifi.gateway_probe_start) then return end
    if now - link_at < LINK_CHECK_MS then return end
    link_at = now
    if not ez.wifi.gateway_probe_start() then return end
    stats.probes = stats.probes + 1
    ez.system.set_timer(LINK_REPLY_MS, function()
        if not connected() then link_fails = 0; return end
        if ez.wifi.gateway_reachable() then link_fails = 0; return end
        stats.probe_fails = stats.probe_fails + 1
        link_fails = link_fails + 1
        if link_fails < LINK_FAILS then
            -- Ask again soon instead of a full period later.
            link_at = ez.system.millis() - LINK_CHECK_MS + 5000
            return
        end
        link_fails = 0
        stats.reconnects = stats.reconnects + 1
        ez.log("[wifi_power] gateway does not answer, reconnecting")
        M.hold(LINK_RECOVER_MS)
        if ez.wifi.reconnect then ez.wifi.reconnect() end
        if ez.bus and ez.bus.post then ez.bus.post("wifi/link_stale", {}) end
    end)
end

local function check()
    apply_ps()
    link_check(ez.system.millis())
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
    apply_ps()
end

M._check = check

--- @bus wifi/idle_off
--- Posted after the idle timeout turned WiFi off.
--- @payload {}

--- @bus wifi/idle_resumed
--- Posted when need() starts reconnecting after an idle power-off.
--- @payload {}

--- @bus wifi/link_stale
--- Posted when the gateway stopped answering while the modem was dozing
--- and the station is being reconnected.
--- @payload {}

--- @pref wifi_idle_off
--- Minutes without a network user before WiFi is turned off; 0 = never.

--- @pref wifi_modem_slp
--- "1" lets the WiFi modem doze between beacons while nothing uses the
--- network; "0" (default) keeps it awake whenever WiFi is on.

return M
