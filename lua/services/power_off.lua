-- Real power off (issue #335).
--
-- run() saves what Lua owns (GPS track, pending DM and
-- channel history, log buffer), shows a short
-- message and calls ez.system.power_off(), which parks the hardware, cuts the
-- peripheral rail and deep-sleeps. Holding the trackball click for
-- about a second boots the device again.
--
-- confirm() is the user-facing entry: a bottom sheet that spells out
-- that no messages arrive while off.

local M = {}

local function flush_lua_state()
    local ok, track = pcall(require, "services.gps_track")
    if ok and track and track.is_active and track.is_active() then
        pcall(track.stop)
    end
    for _, name in ipairs({ "services.direct_messages", "services.channels" }) do
        local svc = package.loaded[name]
        if svc and svc.flush_pending then pcall(svc.flush_pending) end
    end
    -- Deliberate power off: next boot starts on the Desktop (issue #384).
    local oku, ur = pcall(require, "services.ui_restore")
    if oku and ur then pcall(ur.clear) end
    local okl, lp = pcall(require, "services.log_persist")
    if okl and lp and lp.flush then pcall(lp.flush) end
end

local function draw_goodbye()
    local d = ez.display
    if not (d and d.fill_rect and d.flush) then return end
    local theme = require("ezui.theme")
    local w, h = d.get_width and d.get_width() or 320, d.get_height and d.get_height() or 240
    pcall(function()
        d.fill_rect(0, 0, w, h, theme.color("BG"))
        d.draw_text(w // 2 - 40, h // 2 - 6, "Powering off...", theme.color("TEXT"))
        d.flush()
    end)
end

local function refused(why)
    ez.log("[Power] power off deferred: " .. tostring(why))
    local ok, notif = pcall(require, "services.notifications")
    if ok and notif and notif.post then
        pcall(notif.post, { title = "Power off postponed",
            body = "Wait until the " .. tostring(why):gsub(" in progress", "") ..
                " finishes.", source = "power" })
    end
    return false, why
end

--- Save state and power off. Never returns on hardware unless refused.
--- Refused (returns false, reason) while an OTA update is downloading or
--- writing flash; nothing is stopped or saved in that case.
--- @function run(opts)
--- @param opts table|nil `{ wake_seconds = n }` adds a timer wake (testing)
function M.run(opts)
    opts = opts or {}
    local blocker = ez.system.power_off_blocker and ez.system.power_off_blocker()
    if blocker then return refused(blocker) end
    flush_lua_state()
    draw_goodbye()
    local _, why = ez.system.power_off(opts.wake_seconds or 0)
    -- Only reached when C++ refused after the Lua check (race) or off-hardware.
    if why then return refused(why) end
end

--- Ask, then power off.
--- @function confirm()
function M.confirm()
    local dialog = require("ezui.dialog")
    dialog.confirm({
        title    = "Power off?",
        message  = "No messages arrive while off (a paired home node " ..
            "keeps DMs). Hold the trackball click about 1 s to turn " ..
            "it back on.",
        ok_label     = "Power off",
        ok_variant   = "destructive",
        cancel_label = "Back",
    }, function() M.run() end)
end

return M
