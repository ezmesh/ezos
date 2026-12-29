-- Remote control over WiFi (issue #320): device-side policy around the
-- ez.remote bindings. The listener itself lives in C++
-- (src/remote/wifi_remote.cpp).
--
-- The on/off switch is not persisted: every boot starts with the listener
-- off, so a device that reboots in a bag never listens on its own. Only
-- the idle timeout is a pref (rc_idle_min, minutes, default 30).
--
-- init() subscribes to the two bus topics so a pair request gets a
-- confirm dialog wherever the user is, and auto-off events become a
-- notification.

local M = {}

M.PREF_IDLE = "rc_idle_min"
M.IDLE_CHOICES = { 10, 30, 60, 120 }

--- Idle auto-off in minutes (pref rc_idle_min, default 30).
--- @function idle_minutes()
--- @return number
function M.idle_minutes()
    local v = tonumber(ez.storage.get_pref(M.PREF_IDLE, "30")) or 30
    if v < 1 then v = 30 end
    return v
end

--- Store the idle auto-off; applies the next time the listener starts.
--- @function set_idle_minutes(min)
--- @param min Minutes (1..1440)
function M.set_idle_minutes(min)
    ez.storage.set_pref(M.PREF_IDLE, tostring(min))
end

--- True while the listener is on.
--- @function active()
--- @return boolean
function M.active()
    return ez.remote ~= nil and ez.remote.wifi_active()
end

--- Start or stop the listener.
--- @function set_enabled(on)
--- @param on boolean
--- @return true, or false and a reason
function M.set_enabled(on)
    if not ez.remote then return false, "not supported" end
    return ez.remote.wifi_enable(on, M.idle_minutes())
end

local REASONS = {
    idle    = "Turned off after the idle time",
    wifi    = "Turned off: Wi-Fi disconnected",
    network = "Turned off: Wi-Fi network changed",
}

--- Subscribe to remote/pair_request and remote/changed. Call once at boot.
--- @function init()
function M.init()
    if M._subs or not ez.remote then return end
    M._subs = {
        ez.bus.subscribe("remote/pair_request", function(_, data)
            local code = type(data) == "table" and data.code or "??????"
            require("ezui.dialog").confirm({
                title = "Pair remote host?",
                message = "A computer asks for remote control over Wi-Fi. "
                    .. "Accept only if it shows code " .. code .. ".",
                ok_label = "Pair",
                cancel_label = "Reject",
            }, function()
                ez.remote.wifi_pair_decide(true)
            end, function()
                ez.remote.wifi_pair_decide(false)
            end)
        end),
        ez.bus.subscribe("remote/changed", function(_, data)
            local reason = type(data) == "table" and REASONS[data.reason]
            if reason then
                local ok, notif = pcall(require, "services.notifications")
                if ok then
                    notif.post({ title = "Remote control off", body = reason,
                                 source = "system" })
                end
            end
        end),
    }
end

return M
