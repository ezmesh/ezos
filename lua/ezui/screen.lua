-- ezui.screen: Screen stack manager with declarative build lifecycle
-- Screens define a build(state) method that returns a node tree.
-- State changes via set_state() trigger rebuild and redraw.

local node = require("ezui.node")
local focus = require("ezui.focus")
local theme = require("ezui.theme")
local async = require("ezui.async")

local screen = {}

-- Optional modules looked up from per-pass code (update, render, status).
-- A successful require is cached here so the main loop does not pay a
-- pcall + package.loaded lookup for each of them on every pass. A
-- failed lookup is retried next time, since some services load late.
local _mods = {}
local function mod(name)
    local m = _mods[name]
    if m then return m end
    local ok, r = pcall(require, name)
    if ok and r then
        _mods[name] = r
        return r
    end
    return nil
end

-- Idle-ladder prefs (ss_timeout, ss_autodim, disp_off_delay, light_sleep).
-- Each is an NVS read (about 3 ms at the idle CPU clock), and this runs on
-- every loop pass, so they are read again only after a pref was written
-- (ez.storage.pref_writes() moved). Without that counter (host tests) they
-- are re-read once per second.
local _ladder = { at = -100000 }
local function ladder_prefs(now)
    local writes = ez.storage.pref_writes and ez.storage.pref_writes()
    local stale
    if writes ~= nil then
        stale = writes ~= _ladder.writes
    else
        stale = now - _ladder.at >= 1000
    end
    if stale then
        _ladder.at = now
        _ladder.writes = writes
        _ladder.timeout = tonumber(ez.storage.get_pref("ss_timeout", 0)) or 0
        _ladder.autodim = (ez.storage.get_pref("ss_autodim", "1") == "1")
        _ladder.off_delay = tonumber(ez.storage.get_pref("disp_off_delay", 5)) or 5
        _ladder.light_sleep = ez.storage.get_pref("light_sleep", "1") == "1"
    end
    return _ladder
end

-- Screen stack
screen.stack = {}
screen.dirty = true
screen.last_render = 0
screen.frame_interval = 33  -- ~30 FPS

-- Global status bar state, refreshed by update_status() from sensor APIs.
-- Populated into a reusable node each frame before drawing.
screen.status = {
    battery     = nil,
    charging    = false,
    time        = nil,
    radio_ok    = nil,
    signal_bars = 0,
    node_id     = nil,
    wifi_bars   = nil,
    gps_bars    = nil,
    power_tag   = nil,   -- "lp" (frugal) / "LP" (survival) / nil
    input_tag   = nil,   -- "nav" / "+A" etc. from services.accessibility
    title       = nil,
}

screen.status_interval = 5000  -- poll hardware every 5s
screen.status_last = -10000    -- negative so the first update() runs the poll immediately

-- Screensaver: overlay drawn on top of the current screen after idle
-- timeout to exercise subpixels. Dismissed on any keypress. Seeded
-- to the boot timestamp (rather than 0) so the activation gate fires
-- even if the device sits idle from boot without a keypress -- which
-- is exactly the scenario the screensaver is designed for.
screen.last_input_time = ez.system.millis()  -- millis() of last keypress (or boot)

-- Idle ladder: dim -> screensaver -> panel-off. Driven from screen.update()
-- by comparing now - last_input_time against ss_timeout and disp_off_delay.
-- Stage 0 = active, 1 = dim, 2 = screensaver (existing behaviour), 3 = panel
-- off (backlight 0, render loop suspended). Wakelocks held in `_wakelocks`
-- keep the ladder pinned to stage 0; an empty table means "no inhibitors".
screen.idle_stage = 0
screen._normal_brightness = nil  -- cached on first dim, restored on wake
screen._wakelocks = {}

-- Pre-dim lead time: ramp to dim brightness this many ms BEFORE the
-- screensaver fires. The issue spec calls this out as 30 s; tunable
-- via ss_predim pref (seconds, 0 disables the dim stage).
screen.predim_lead_default = 30

-- Node reused every frame to render the global status bar. Keeping one
-- instance avoids a garbage-generating allocation per frame.
local _status_node = { type = "status_bar" }

-- Persistent fields per node type — copied from the previous tree onto
-- the freshly-built one each rebuild so scroll positions, dropdown-open
-- flags, cursors, etc. survive a set_state(). Without this, any screen
-- that calls set_state periodically (GPS live status, etc.) would reset
-- scroll to 0 and collapse open dropdowns on every tick.
local _PERSISTENT_FIELDS = {
    scroll     = { "scroll_offset" },
    dropdown   = { "_open", "_cursor", "_scroll" },
    text_input = { "_cursor", "_last_bs_ms" },
}

local function _persist_state(old, new)
    if not old or not new then return end
    if old.type == new.type then
        local fields = _PERSISTENT_FIELDS[old.type]
        if fields then
            for _, k in ipairs(fields) do
                if old[k] ~= nil then new[k] = old[k] end
            end
        end
    end
    if old.children and new.children then
        local n = math.min(#old.children, #new.children)
        for i = 1, n do
            _persist_state(old.children[i], new.children[i])
        end
    end
end

-- Wake the renderer whenever async activity begins or ends so the spinner
-- appears/disappears promptly (the status-bar widget keeps itself animating
-- while busy).
async.on_busy_change(function() screen.dirty = true end)

-- ---------------------------------------------------------------------------
-- Toast: brief overlay shown when a new notification is posted.
--
-- Rendered just below the global status bar, dismissed automatically
-- after a few seconds (longer for sticky notifications) or sooner on
-- the next user keypress. We only ever show one at a time -- a fresh
-- post replaces the active toast, which matches how short-lived OS
-- notifications behave on phones.
-- ---------------------------------------------------------------------------

screen.toast = nil  -- { title, body, expires_at_ms, source, action }

local TOAST_DURATION_MS         = 4000
local TOAST_STICKY_DURATION_MS  = 8000
local TOAST_HEIGHT_DEFAULT      = 36
-- Pixel icon drawn on the toast per notification source tag.
local TOAST_ICON = {
    dm = "msg", channel = "msg", rxn = "msg", file = "file", battery = "power",
    power = "power", sd = "sd", ota = "upload", gps = "gps", system = "gear",
}

--- Show toast.
--- @function show_toast(notif)
function screen.show_toast(notif)
    if not notif or not notif.title then return end
    local now = ez.system.millis()
    local dur = notif.sticky and TOAST_STICKY_DURATION_MS or TOAST_DURATION_MS
    -- Accessibility override (pref `toast_secs`): 0 keeps the toast up
    -- until a key press or a newer toast replaces it; a positive value
    -- is an explicit duration; -1 (default) keeps the 4 s / 8 s split.
    local acc = mod("services.accessibility")
    local acc_ok = acc ~= nil
    local secs = acc_ok and acc.toast_secs() or -1
    if secs == 0 then
        dur = math.huge
    elseif secs > 0 then
        dur = secs * 1000
    end
    screen.toast = {
        title         = notif.title,
        body          = notif.body,
        source        = notif.source,
        action        = notif.action,
        posted_ms     = notif.timestamp or now,
        expires_at_ms = now + dur,
    }
    screen.dirty = true
end

--- True if (x, y) is inside the toast drawn on the last frame.
--- @function toast_hit(x, y)
function screen.toast_hit(x, y)
    local r = screen.toast and screen.toast._rect
    if not r then return false end
    return x >= r[1] and x < r[1] + r[3] and y >= r[2] and y < r[2] + r[4]
end

--- Run the toast's action (Alt+Enter, or a tap on the toast), or just
--- dismiss it when it has none. Refused while the lockscreen is up:
--- some actions (open a DM, OTA restart) would otherwise bypass it.
--- @function activate_toast()
function screen.activate_toast()
    local t = screen.toast
    if not t then return end
    local fn = t.action and t.action.on_press
    if type(fn) ~= "function" then screen.dismiss_toast(); return end
    local lk = mod("services.lockscreen")
    if lk and lk.is_locked() then return end
    screen.dismiss_toast()
    local ok, err = pcall(fn)
    if not ok then
        ez.log("[Toast] action error: " .. tostring(err))
    end
end

--- Dismiss toast.
--- @function dismiss_toast()
function screen.dismiss_toast()
    if screen.toast then
        screen.toast = nil
        screen.dirty = true
    end
end

-- Subscribe to the notifications service via the bus. Lazy because
-- ez.bus may not be ready at module-load time; the first update() call
-- (after boot) is a safe place to wire it up.
local _toast_subscribed = false
local function ensure_toast_subscribed()
    if _toast_subscribed then return end
    if not (ez and ez.bus and ez.bus.subscribe) then return end
    ez.bus.subscribe("notifications/changed", function(_topic, _data)
        local svc = mod("services.notifications")
        local ok = svc ~= nil
        if not ok then return end
        local list = svc.list()
        local top = list and list[1]
        -- DND-silenced notifications still land in the list (so the
        -- unread count updates) but don't render a toast and don't
        -- wake the panel. The user catches up next time they look at
        -- the device.
        -- Toast only a notification that is new since the last one shown:
        -- dismiss()/mark_all_read() fire the same event and must not
        -- re-toast the list head. Screens that already show the
        -- notification (the Notifications list, def.no_toast) skip it,
        -- or the toast would cover the very row it announces.
        local fresh = top and top.id ~= screen._toast_last_id
        if fresh then screen._toast_last_id = top.id end
        local cur = screen.peek()
        local covered = cur and cur._def and cur._def.no_toast
        if fresh and not top.silent and not covered then
            screen.show_toast(top)
        end
        -- An incoming notification is a "high-priority" wake signal:
        -- if the panel is off or dim the user should see the toast
        -- without having to touch the device. notify_input() handles
        -- restoring brightness + clearing the idle stage. Gate on
        -- idle_stage so dismiss()/dismiss_source()/mark_all_read()
        -- (which fire the same bus event) don't wake the panel from
        -- background subscribers -- e.g. the OTA flow calling
        -- dismiss_source("ota") after an update would otherwise pull
        -- the device out of stage 3 every time. Also skip the wake on
        -- silent (DND) notifications -- the whole point is "don't
        -- light the panel".
        if screen.idle_stage ~= 0 and not (top and top.silent) then
            screen.notify_input()
        end
    end)
    _toast_subscribed = true
end

-- Wire bus events that should hold a wakelock for the duration of an
-- activity. Lazy for the same reason as the toast subscriber: ez.bus
-- must be live. The tags are namespaced so multiple subsystems can
-- coexist without one releasing another's lock.
local _wakelock_subscribed = false
local function ensure_wakelock_subscribed()
    if _wakelock_subscribed then return end
    if not (ez and ez.bus and ez.bus.subscribe) then return end

    -- File transfer in progress: hold a wakelock from the first
    -- progress event (which fires on connect/transferring) until
    -- file/done or file/error.
    ez.bus.subscribe("file/progress", function(_t, _d)
        screen.acquire_wakelock("file_transfer")
    end)
    ez.bus.subscribe("file/done", function(_t, _d)
        screen.release_wakelock("file_transfer")
    end)
    ez.bus.subscribe("file/error", function(_t, _d)
        screen.release_wakelock("file_transfer")
    end)

    _wakelock_subscribed = true
end

-- Shorten `text` with "..." so it fits `max_w` pixels in the current font.
local function fit_text(text, max_w)
    if theme.text_width(text) <= max_w then return text end
    while #text > 1 and theme.text_width(text .. "...") > max_w do
        text = text:sub(1, -2)
    end
    return text .. "..."
end

-- Accessibility `focus_detail`: a large readout of the focused control
-- (label, value, primary action) at the bottom of the screen, for users
-- who cannot read the small widget text. Drawn above the screen content,
-- below toasts.
function screen._draw_focus_detail(d)
    local acc = mod("services.accessibility")
    local acc_ok = acc ~= nil
    if not (acc_ok and acc.focus_detail()) then return end
    local n = focus.current()
    if not n then return end
    local info = focus.describe(n)
    local dl = require("ezui.dl")
    local pad = 6
    theme.set_font("ark16")
    local fh16 = theme.font_height()
    local lines = { info.label }
    if info.value ~= "" then lines[#lines + 1] = info.value end
    local h = fh16 * #lines + pad * 2
    theme.set_font("ark12")
    local fh12 = theme.font_height()
    h = h + fh12 + 2
    local w = theme.SCREEN_W - 8
    local x = 4
    local y = theme.SCREEN_H - h - 4
    dl.box(d, x, y, w, h, 3, theme.color("INK"))
    dl.ring(d, x, y, w, h, 3, theme.color("ACCENT"), theme.color("INK"), 2)
    theme.set_font("ark16")
    local ty = y + pad
    for i, line in ipairs(lines) do
        d.draw_text(x + pad, ty, fit_text(line, w - pad * 2),
            theme.color(i == 1 and "TEXT" or "ACCENT"))
        ty = ty + fh16
    end
    theme.set_font("ark12")
    d.draw_text(x + pad, ty + 2, fit_text(info.action, w - pad * 2),
        theme.color("MUTED"))
end

function screen._draw_toast(d)
    local t = screen.toast
    if not t then return end
    local now = ez.system.millis()
    if now >= t.expires_at_ms then
        screen.toast = nil
        return
    end

    -- Geometry: full width, just below status bar. Body wraps to a
    -- second line if there's room.
    theme.set_font("ark12")
    local fh = theme.font_height()
    local pad = 4
    local has_body = t.body and t.body ~= ""
    local has_action = t.action and t.action.label
    -- Title, optional body and optional action hint each get their own
    -- row so none overlap at any font height.
    local rows = 1 + (has_body and 1 or 0) + (has_action and 1 or 0)
    local h = fh * rows + pad * (rows + 1)
    if rows == 1 then h = fh + pad * 2 end
    if h < TOAST_HEIGHT_DEFAULT then h = TOAST_HEIGHT_DEFAULT end
    local y = theme.STATUS_H + 2
    local w = theme.SCREEN_W - 8
    local x = 4

    -- Design toast: an opaque S2 sheet with a 1 px LINE ring, stepped
    -- corners and a drop shadow, so nothing underneath shows through the
    -- 1-bit text. A 2 px accent bar and the source icon sit on the left;
    -- the age ("now", "2m") is right-aligned on the title row.
    local dl = require("ezui.dl")
    dl.shadow(d, x, y, w, h, 2, 4)
    dl.ring(d, x, y, w, h, 2, theme.color("LINE"), theme.color("S2"), 1)
    d.fill_rect(x + 3, y + 4, 2, h - 8, theme.color("ACCENT"))
    dl.icon(d, TOAST_ICON[t.source] or "bell", x + 9, y + pad, theme.color("ACCENT"))

    local tx = x + 30
    local ty = y + pad
    local age_s = math.max(0, (now - (t.posted_ms or now)) // 1000)
    local age = age_s < 60 and "now" or (age_s < 3600 and (age_s // 60) .. "m"
        or (age_s // 3600) .. "h")
    local aw = theme.text_width(age)
    d.draw_text(x + w - aw - 8, ty, age, theme.color("MUTED"))
    -- Long peer-supplied titles/bodies are cut with an ellipsis so they
    -- never run past the sheet, whatever the text size.
    local text_util = require("ezui.text")
    local max_tw = w - (tx - x) - 8
    d.draw_text(tx, ty, text_util.truncate(t.title, max_tw - aw - 6), theme.color("TEXT"))
    if has_body then
        d.draw_text(tx, ty + fh + 2, text_util.truncate(t.body, max_tw),
            theme.color("TEXT_MUTED"))
    end

    -- Action hint on the right edge so the user knows the toast is
    -- not just informational. Drawn only when an action is attached.
    -- The "ALT+ENTER" prefix matches the key gate in handle_input --
    -- bare ENTER would dismiss the toast without invoking the action.
    -- Drawn as keycaps like the hint bar; a tap on the toast runs the
    -- action too (touch_input checks screen.toast_hit).
    if t.action and t.action.label then
        local label = t.action.label
        local lw = theme.text_width(label)
        local kh = theme.M.KEYCAP_H
        local ry = y + h - fh - pad
        local kx = x + w - 8 - lw - 4 - dl.keycap_width("enter") - 2 - dl.keycap_width("alt")
        local ky = ry + (fh - kh) // 2
        kx = kx + dl.keycap(d, kx, ky, "alt") + 2
        kx = kx + dl.keycap(d, kx, ky, "enter") + 4
        theme.set_font("ark12")
        d.draw_text(kx, ry, label, theme.color("ACCENT"))
    end
    t._rect = { x, y, w, h }

    -- Keep redrawing until the toast expires so it disappears on time
    -- without needing other activity to trigger a frame.
    screen.dirty = true
end

-- Lock-mode overlay: a banner pinned to the bottom of the screen
-- whenever services.input_lock reports locked. Drawn last so it sits
-- above screensaver, toast, and any modal -- it has to stay visible
-- even when the input chain is rejecting everything. The hint says
-- exactly what unlocks the device so the user isn't left wondering
-- why nothing responds.
function screen._draw_lock_overlay(d)
    local lock_svc = mod("services.input_lock")
    local ok = lock_svc ~= nil
    if not ok or not lock_svc.is_locked() then return end

    theme.set_font("ark12")
    local fh = theme.font_height()
    local pad = 4
    local h = fh + pad * 2
    local y = theme.SCREEN_H - h
    local w = theme.SCREEN_W

    -- Black bar with white text, regardless of theme/accent. The lock
    -- is a system-level state, not user-themed content, and a fixed
    -- high-contrast pair stays readable when the user has picked a
    -- light accent (green, yellow) that would otherwise wash out the
    -- label. Lock icon glyphs aren't in the ASCII font (see CLAUDE.md
    -- "On-device font character set"), so the prefix is plain text.
    d.fill_rect(0, y, w, h, 0x0000)         -- black
    d.fill_rect(0, y, w, 1, theme.color("ACCENT"))  -- thin accent top edge

    local label = "Locked -- Shift+Alt+U to unlock"
    local lw = theme.text_width(label)
    local lx = math.floor((w - lw) / 2)
    d.draw_text(lx, y + pad, label, 0xFFFF)  -- white
end

-- ---------------------------------------------------------------------------
-- Status polling
-- ---------------------------------------------------------------------------

--- Returns the usable screen area (minus global status bar) for the given
--- screen instance. Screens can opt out via a truthy `fullscreen` field.
--- @function content_area(inst)
function screen.content_area(inst)
    local top = theme.STATUS_H
    if inst and inst._def and inst._def.fullscreen then top = 0 end
    return 0, top, theme.SCREEN_W, theme.SCREEN_H - top
end

--- Update status.
--- @function update_status()
function screen.update_status()
    local now = ez.system.millis()
    if now - screen.status_last < screen.status_interval then return end
    screen.status_last = now

    local s = screen.status
    local changed = false

    local bat = ez.system.get_battery_percent and ez.system.get_battery_percent() or nil
    if bat ~= s.battery then s.battery = bat; changed = true end

    local chg = ez.system.is_charging and ez.system.is_charging() or false
    if chg ~= s.charging then s.charging = chg; changed = true end

    local tstr = nil
    if ez.system.get_time then
        local t = ez.system.get_time()
        if t and t.hour then
            -- Re-read the format pref each tick rather than caching it:
            -- the Time settings screen writes it on toggle and we want
            -- the bar to flip immediately without a reboot. Lookup is a
            -- single NVS read, cheap enough at 1 Hz.
            local fmt = ez.storage.get_pref("time_format", "24h")
            if fmt == "12h" then
                local h = t.hour % 12
                if h == 0 then h = 12 end
                local ampm = t.hour < 12 and "a" or "p"
                tstr = string.format("%d:%02d%s", h, t.min or t.minute or 0, ampm)
            else
                tstr = string.format("%02d:%02d", t.hour, t.min or t.minute or 0)
            end
        end
    end
    if tstr ~= s.time then s.time = tstr; changed = true end

    local radio_ok = ez.mesh and ez.mesh.is_initialized and ez.mesh.is_initialized() or false
    if radio_ok ~= s.radio_ok then s.radio_ok = radio_ok; changed = true end

    local nid = (radio_ok and ez.mesh.get_short_id) and ez.mesh.get_short_id() or nil
    if nid ~= s.node_id then s.node_id = nid; changed = true end

    -- WiFi: nil while the radio is off or idle (indicator hidden), 0 while a
    -- connection attempt is running (drawn muted), 1..3 once connected,
    -- from RSSI: better than -60 dBm -> 3, better than -70 -> 2, else 1.
    -- Read here, once per status tick, never from the draw path.
    local wifi_bars = nil
    if ez.wifi and ez.wifi.is_connected and ez.wifi.is_connected() then
        local rssi = ez.wifi.get_rssi and ez.wifi.get_rssi() or 0
        if     rssi > -60 then wifi_bars = 3
        elseif rssi > -70 then wifi_bars = 2
        else                   wifi_bars = 1
        end
    elseif ez.wifi and ez.wifi.get_status and ez.wifi.get_status() == "connecting" then
        wifi_bars = 0
    end
    if wifi_bars ~= s.wifi_bars then s.wifi_bars = wifi_bars; changed = true end

    -- GPS: only show when the user has the service enabled. Use satellite
    -- count to gauge quality (>=8 → 3, >=5 → 2, fix → 1, searching → 0).
    local gps_bars = nil
    local gps_svc = mod("services.gps")
    local gps_ok = gps_svc ~= nil
    if gps_ok and gps_svc.is_enabled() then
        local sats = ez.gps and ez.gps.get_satellites and ez.gps.get_satellites() or nil
        local loc = ez.gps and ez.gps.get_location and ez.gps.get_location() or nil
        local n_sats = (type(sats) == "table" and sats.count) or (type(sats) == "number" and sats) or 0
        if     n_sats >= 8 then gps_bars = 3
        elseif n_sats >= 5 then gps_bars = 2
        elseif loc and loc.valid then gps_bars = 1
        else                    gps_bars = 0
        end
    end
    if gps_bars ~= s.gps_bars then s.gps_bars = gps_bars; changed = true end
    -- GPS power indicator (#327): nothing while the receiver sleeps,
    -- "searching" while powered without a fix, "fix" with one.
    local gps_state = false
    if gps_ok and gps_svc.power_state then
        local st = gps_svc.power_state()
        if st ~= "off" then gps_state = st end
    end
    if gps_state ~= s.gps_state then s.gps_state = gps_state; changed = true end

    -- Power tier indicator. Empty string from short_indicator() is
    -- normalised to nil so the bar renderer can skip the slot.
    -- False must be copied into the reused status node when sharing stops.
    -- Nil disappears from pairs(s), leaving the old LIVE label in that node.
    local live_tag = require("services.live_location").status().active and "LIVE" or false
    if live_tag ~= s.live_tag then s.live_tag = live_tag; changed = true end
    local repeating = ez.mesh.repeater()
    local power_tag = nil
    local power_svc = mod("services.power")
    local pwr_ok = power_svc ~= nil
    if pwr_ok and power_svc.short_indicator then
        local t = power_svc.short_indicator()
        if t and t ~= "" then power_tag = t end
    end
    -- Moving mode: cached DM routes are only used if learned nearby.
    local motion_svc = package.loaded["services.motion"]
    if type(motion_svc) == "table" and motion_svc.is_moving and motion_svc.is_moving() then
        power_tag = (power_tag and power_tag .. " " or "") .. "MV"
    end
    if repeating.active then
        local count = repeating.relayed > 999 and "999+" or tostring(repeating.relayed)
        power_tag = (power_tag and power_tag .. " " or "") .. "R" .. count
    end
    -- The radio is on a Meshtastic mesh: MeshCore hears and sends nothing.
    if ez.radio and ez.radio.get_profile and ez.radio.get_profile() == "meshtastic" then
        power_tag = (power_tag and power_tag .. " " or "") .. "MT"
    end
    -- WiFi remote-control listener (issue #320) must always be visible.
    if ez.remote and ez.remote.wifi_active() then
        power_tag = (power_tag and power_tag .. " " or "") .. "RC"
    end
    -- Bluetooth link (issue #258): "BT" while on, "BT+" with a paired
    -- phone connected.
    if ez.ble then
        local bst = ez.ble.status().state
        if bst ~= "off" then
            power_tag = (power_tag and power_tag .. " " or "") .. (bst == "secured" and "BT+" or "BT")
        end
    end
    -- SOS is transmitting (possibly resumed after a reboot): always visible.
    local sos_svc = package.loaded["services.sos"]
    if type(sos_svc) == "table" and sos_svc.active and sos_svc.active() then
        power_tag = "SOS" .. (power_tag and " " .. power_tag or "")
    end
    if power_tag ~= s.power_tag then s.power_tag = power_tag; changed = true end

    if changed then screen.dirty = true end
end

-- Draw the global status bar. Called by render() before flushing.
-- ``transparent`` lets the active screen request a dithered background so
-- the wallpaper underneath shows through (desktop only, currently).
--
-- ``extras`` is an optional table from the screen definition's
-- ``status_extras(inst)`` hook. Recognised keys: ``left_label`` (replaces
-- the short node ID on the left), ``mesh_nodes`` (heard-node count) and
-- ``mesh_bars`` (0..3 LoRa signal bars) and ``hide_title`` (skip the
-- centred screen title). They are cleared every frame so
-- a value set by one screen never leaks onto the next.
function screen._draw_status_bar(d, title, transparent, extras, more, no_back)
    local s = screen.status
    for k, v in pairs(s) do _status_node[k] = v end
    -- pairs omits nil fields; clear a repeater/power tag that just ended.
    _status_node.power_tag = s.power_tag
    -- Root screen: node name on the left. Anything pushed on top: back
    -- chevron plus the screen title (design top bar).
    local is_root = #screen.stack <= 1
    -- Screens that swallow Back (no_back) get no chevron (#488).
    _status_node.back = not is_root and not no_back
    _status_node.title = (not is_root and not (extras and extras.hide_title)) and title or nil
    _status_node.transparent = transparent and true or nil
    _status_node.left_label = extras and extras.left_label or nil
    _status_node.label = is_root and (_status_node.left_label or s.node_id) or nil
    _status_node.mesh_nodes = extras and extras.mesh_nodes or nil
    _status_node.mesh_bars  = extras and extras.mesh_bars or nil
    _status_node.more = more and true or nil
    node.draw(_status_node, d, 0, 0, theme.SCREEN_W, theme.STATUS_H)
    -- Tap target for "Back" in the top bar (chevron + title), consumed
    -- by ezui.touch_input; nil on the root screen.
    screen.back_hit_w = _status_node._back_w
    -- Left edge of the "more" icon's tap target (nil when the screen
    -- has no actions menu), consumed by ezui.touch_input.
    screen.more_hit_x = _status_node._more_x
end

local function is_menu_chord(key)
    return key.alt and not key.shift and key.character
        and (key.character == "m" or key.character == "M") and true or false
end

--- Open the actions sheet of `inst` (the items its def's menu(self)
--- returns). Returns true when a sheet was pushed, false when the screen
--- has no menu or it returned no items.
--- @function open_menu(inst)
function screen.open_menu(inst)
    local items = {}
    if screen.has_menu(inst) then
        local ok_menu, res = pcall(inst._def.menu, inst)
        if not ok_menu then
            screen.fault(inst, "menu", res)
            return true
        end
        for _, it in ipairs(res or {}) do items[#items + 1] = it end
    end
    -- Hints the hint bar had no room for (#501) are listed too, unless a
    -- menu item already carries that key.
    for _, it in ipairs(screen.overflow_items(items)) do items[#items + 1] = it end
    if #items == 0 then return false end
    local MenuDialog = require("screens.dialog.menu")
    screen.push(screen.create(MenuDialog,
        MenuDialog.initial_state(items, inst.title)))
    return true
end

--- Menu items for the hints dropped from the last drawn hint bar
--- (dl._hint_overflow). Each injects the hint's key. Hints whose key is
--- already a `key` of one of `existing` are skipped, as are direction
--- pairs (lr, ud) that have no single key to send.
--- @function overflow_items(existing)
function screen.overflow_items(existing)
    local dlm = package.loaded["ezui.dl"]
    local over = dlm and dlm._hint_overflow or {}
    local have = {}
    for _, it in ipairs(existing or {}) do
        if type(it.key) == "string" then have[it.key:lower()] = true end
    end
    local ti = require("ezui.touch_input")
    local out = {}
    for _, h in ipairs(over) do
        local k = type(h[1]) == "string" and h[1] or ""
        local key = ti._hint_key and ti._hint_key(k)
        if key and not have[k:lower()] then
            have[k:lower()] = true
            local label = h[2] or k
            out[#out + 1] = {
                title = label:sub(1, 1):upper() .. label:sub(2),
                key = k,
                on_press = function() screen.inject_key(key) end,
            }
        end
    end
    return out
end

--- Called by a dl_top_bar node drawn inside a screen's tree: records the
--- back chevron's tap target (width `w`, bar bottom `bottom`) when that
--- tree belongs to the screen being rendered on top. Trees drawn as a
--- backdrop (dialog sheets redraw the screen below) set
--- `screen._drawing_inst` to their own instance, so they never register.
--- @function note_tree_back(w, bottom)
function screen.note_tree_back(w, bottom)
    if screen._drawing_inst and screen._drawing_inst == screen.peek() then
        screen._tree_back_w, screen._tree_back_h = w, bottom
    end
end

--- False when the screen swallows Back, so the top bar shows no back
--- chevron and a tap there does nothing (#488). A screen def opts out
--- with `no_back = true`, or `no_back = function(inst) ... end` when it
--- depends on state (the passphrase screen can be cancelled only when
--- it was opened with a cancel callback).
--- @function back_allowed(inst)
function screen.back_allowed(inst)
    local nb = inst and inst._def and inst._def.no_back
    if type(nb) == "function" then
        local ok, r = pcall(nb, inst)
        return not (ok and r)
    end
    return not nb
end

--- True when `inst` defines an actions menu (a `menu(self)` method on its
--- screen def). Drives the top bar "more" icon and the hint bar's
--- automatic "Alt+M more" entry.
--- @function has_menu(inst)
function screen.has_menu(inst)
    return inst ~= nil and inst._def ~= nil and type(inst._def.menu) == "function"
end

-- ---------------------------------------------------------------------------
-- Screen instance creation
-- ---------------------------------------------------------------------------

--- Create a screen instance. screen_def is the screen's module table.
--- initial_state is the starting state table.
--- @function create(screen_def, initial_state)
-- ---------------------------------------------------------------------------
-- Fault containment (issue #479)
-- ---------------------------------------------------------------------------
-- A Lua error in a screen's build, update, draw, key handler or lifecycle
-- hook used to escape into main_loop, which then failed on every pass:
-- the UI froze and the loop spun with no idle wait. Each of those calls
-- now runs under pcall. The first error marks the screen faulted: the
-- error is logged, the screen stops being built, updated and drawn, and
-- an error card with a Back hint takes its place. Back pops it (on the
-- root screen, where there is nothing to pop to, Back rebuilds it).

-- Printable ASCII only (the on-device fonts draw nothing else), at most
-- 240 bytes.
local function fault_text(err)
    local msg = tostring(err):gsub("[^\32-\126]", "?")
    if #msg > 240 then msg = msg:sub(1, 237) .. "..." end
    return msg
end

--- Mark a screen as failed: log the error, drop its node tree and show
--- an error card with Back in its place until it is popped. Called by
--- the screen manager when one of the screen's functions raises; only
--- the first error is kept.
--- @function fault(inst, phase, err)
--- @param inst Screen instance that raised
--- @param phase Where it raised ("build", "update", "draw", "key", "enter", ...)
--- @param err The error value
function screen.fault(inst, phase, err)
    if not inst or inst._fault then return end
    local msg = fault_text(err)
    inst._fault = { phase = phase, message = msg }
    inst._tree = nil
    ez.log(string.format("[Screen] %s error in '%s': %s",
        tostring(phase), tostring(inst.title), msg))
    if screen.peek() == inst then
        focus.chain = {}
        focus.index = 0
        focus.editing = false
    end
    screen.dirty = true
end

-- Calls inst[name](inst, ...) when it exists; an error faults the screen.
-- Returns false when it raised.
local function guarded(inst, name, phase, ...)
    local fn = inst[name]
    if not fn then return true end
    local ok, err = pcall(fn, inst, ...)
    if not ok then screen.fault(inst, phase, err) end
    return ok
end

-- Calls a teardown hook (on_leave / on_exit). An error there is logged
-- but does not fault the screen: the screen is going away or under
-- another one, and stopping the pop would trap the user.
local function guarded_teardown(inst, name)
    local fn = inst[name]
    if not fn then return end
    local ok, err = pcall(fn, inst)
    if not ok then
        ez.log(string.format("[Screen] %s error in '%s': %s",
            name, tostring(inst.title), fault_text(err)))
    end
end

-- Error card drawn in the content area of a faulted screen.
function screen._draw_fault(d, inst, x, y, w, h)
    local f = inst._fault
    local text_util = require("ezui.text")
    theme.set_font("ark16")
    local pad = 8
    local ty = y + pad
    d.draw_text(x + pad, ty, "This screen hit an error", theme.color("RED"))
    ty = ty + theme.font_height() + 6
    theme.set_font("ark12")
    local fh = theme.font_height()
    d.draw_text(x + pad, ty, "Stage: " .. tostring(f.phase), theme.color("MUTED"))
    ty = ty + fh + 4
    -- Word-wrap the message by hand: fixed width, at most what fits above
    -- the hint line.
    local max_w = w - pad * 2
    local bottom = y + h - fh - pad * 2
    local line = ""
    for word in f.message:gmatch("%S+") do
        local try = line == "" and word or (line .. " " .. word)
        if theme.text_width(try) <= max_w then
            line = try
        else
            if line ~= "" then
                if ty + fh > bottom then break end
                d.draw_text(x + pad, ty, line, theme.color("TEXT"))
                ty = ty + fh
            end
            line = text_util.truncate(word, max_w)
        end
    end
    if line ~= "" and ty + fh <= bottom then
        d.draw_text(x + pad, ty, line, theme.color("TEXT"))
    end
    local hint = #screen.stack > 1 and "Back: close this screen" or "Back: try again"
    d.draw_text(x + pad, y + h - fh - pad, hint, theme.color("ACCENT"))
end

-- Keys on a faulted screen: Back (BACKSPACE, the back-arrow key; ESCAPE
-- from the remote tool) or ENTER closes it, everything else is ignored.
local function handle_fault_key(inst, key)
    if key.special ~= "BACKSPACE" and key.special ~= "ESCAPE" and key.special ~= "ENTER" then
        return true
    end
    local now = ez.system.millis()
    if screen._pop_too_soon(key, now) then return true end
    screen.last_pop_time = now
    if #screen.stack > 1 then
        screen.pop()
    else
        inst._fault = nil
        inst:_rebuild()
        screen.dirty = true
    end
    return true
end

function screen.create(screen_def, initial_state)
    local inst = {
        title   = screen_def.title or "",
        _def    = screen_def,
        _state  = initial_state or {},
        _tree   = nil,
        _scroll = nil,  -- Reference to scroll node for focus tracking
    }
    -- Encoded copy of the start state for services.ui_restore (issue
    -- #384), taken now because screens mutate their state table later.
    -- false = not plain data, so this screen can't be restored.
    local ur = mod("services.ui_restore")
    if ur then inst._args_enc = ur.capture_args(initial_state) end

    -- Bind methods from screen_def
    for k, v in pairs(screen_def) do
        if type(v) == "function" and k ~= "new" and k ~= "build" then
            inst[k] = v
        end
    end

    -- State setter: stores partial into state and rebuilds the tree
    -- immediately. Widget-internal state (scroll offset, cursor, dropdown
    -- open flag) is carried over by _persist_state, so rebuilding while
    -- editing is safe.
--- Merge partial state, rebuild the tree and schedule redraw.
--- @function instance:set_state(partial)
--- @param partial Table of fields to merge; omitted fields remain unchanged
    function inst:set_state(partial)
        for k, v in pairs(partial) do
            self._state[k] = v
        end
        self:_rebuild()
        screen.invalidate()
        -- A save_state / save_draft hook may now return something new.
        if self._def.save_state or self._def.save_draft then
            local ur = mod("services.ui_restore")
            if ur then ur.note_state() end
        end
    end

    -- Get current state
--- Return the live state table.
--- @function instance:get_state()
--- @return Current state table
    function inst:get_state()
        return self._state
    end

    -- Internal rebuild
    function inst:_rebuild()
        if self._fault then return end
        local ok, err = pcall(self._rebuild_unprotected, self)
        if not ok then screen.fault(self, "build", err) end
    end

    function inst:_rebuild_unprotected()
        local old_tree = self._tree
        if self._def.build then
            self._tree = self._def.build(self, self._state)
        elseif not self._tree then
            -- A module without build() pushed as a screen (a helper, or a
            -- def missing its builder) would otherwise draw an empty frame.
            self._tree = { type = "empty_state", icon = "info",
                title = "Nothing to show", body = "Press Back to return." }
        end
        if self._tree then
            -- Carry over widget-internal state (scroll offset, dropdown
            -- open flag, input cursor) so a rebuild doesn't visually
            -- snap the user back to the top of a page they'd scrolled.
            if old_tree then
                _persist_state(old_tree, self._tree)
            end
            -- Screens share the display with a global status bar at top;
            -- measure against the content area height so scrollables etc.
            -- size correctly.
            local _, _, aw, ah = screen.content_area(self)
            node.measure(self._tree, aw, ah)
            -- Only rebuild focus chain if this is the active (top) screen,
            -- otherwise a background screen's timer could corrupt focus
            if screen.peek() == self then
                focus.rebuild(self._tree)
            end
        end
    end

    return inst
end

-- ---------------------------------------------------------------------------
-- Stack operations
-- ---------------------------------------------------------------------------

-- Play a transition sound without hard-requiring ui_sounds. pcall so the
-- screen stack keeps working even if the service module failed to load.
local function play_transition(event)
    if screen._quiet then return end
    local ui_sounds = mod("services.ui_sounds")
    local ok = ui_sounds ~= nil
    if ok then ui_sounds.play(event) end
end

-- Whether the screen below an accessibility palette / picker had a text
-- field in edit mode; restored by pop() for defs with restore_caller_focus.
screen.caller_editing = false

-- Forget the touch gesture in progress. A touch that started on one
-- screen must not complete as a tap, long press or drag on another
-- after a push or pop changed what is under the finger.
local function reset_touch_gesture()
    local ti = mod("ezui.touch_input")
    if ti and ti.reset_gesture then ti.reset_gesture() end
end

--- Push.
--- @function push(inst)
function screen.push(inst)
    if not inst then
        ez.log("[Screen] Error: push nil")
        return
    end

    -- Pause current screen
    local current = screen.peek()
    if current then guarded_teardown(current, "on_leave") end

    -- Remember which control was focused so screens that act on their
    -- caller (the accessibility palette) can hand focus back on pop.
    if current then current._saved_focus = focus.index end

    table.insert(screen.stack, inst)
    theme.sync_text_size(inst._def and inst._def.fixed_text)
    reset_touch_gesture()

    -- Reset focus for new screen
    focus.chain = {}
    focus.index = 0
    focus.editing = false

    -- on_enter(false): first show. Screens start timers and bus
    -- subscriptions here exactly once per push; see screen.pop() for
    -- the resume call.
    guarded(inst, "on_enter", "enter", false)
    inst:_rebuild()
    screen.dirty = true
    play_transition("transition_up")
    local ur = mod("services.ui_restore")
    if ur then ur.note_stack(inst) end
end

--- Pop.
--- @function pop()
function screen.pop()
    if #screen.stack <= 1 then return end  -- Never pop the last (root) screen
    local inst = table.remove(screen.stack)
    guarded_teardown(inst, "on_exit")
    -- Screens that act on the screen below them (def.restore_caller_focus)
    -- leave it focused on the same control it had before they opened.
    local restore_focus = inst._def and inst._def.restore_caller_focus
    play_transition("transition_down")

    -- Clear references to help GC
    inst._tree = nil
    inst = nil
    run_gc("collect", "screen-pop")

    -- A finger still down from the popped screen must not lift onto the
    -- one below and activate whatever sits under it.
    reset_touch_gesture()

    -- Restore previous screen
    local current = screen.peek()
    if current then
        focus.chain = {}
        focus.index = 0
        focus.editing = false
        theme.sync_text_size(current._def and current._def.fixed_text)
        -- on_enter(true): the screen is shown again after something on
        -- top of it (dialog, menu sheet, lockscreen, child screen) was
        -- popped. Screens refresh their view here but must not start a
        -- second timer or subscription, or restart a game in progress
        -- (issue #439). Anything paused in on_leave is resumed here.
        guarded(current, "on_enter", "enter", true)
        current:_rebuild()
        if restore_focus and current._saved_focus and #focus.chain > 0 then
            focus.index = math.max(1, math.min(current._saved_focus, #focus.chain))
            focus._update_marks()
        end
        if restore_focus then focus.editing = screen.caller_editing == true end
    end

    screen.dirty = true
    local ur = mod("services.ui_restore")
    if ur then ur.note_stack() end
end

--- Replace.
--- @function replace(inst)
function screen.replace(inst)
    if #screen.stack > 0 then
        local old = table.remove(screen.stack)
        guarded_teardown(old, "on_exit")
        old._tree = nil
        old = nil
        run_gc("collect", "screen-replace")
    end
    screen.push(inst)
end

--- Peek.
--- @function peek()
function screen.peek()
    if #screen.stack == 0 then return nil end
    return screen.stack[#screen.stack]
end

--- Depth.
--- @function depth()
function screen.depth()
    return #screen.stack
end

--- Rebuild and re-measure every screen on the stack. Needed after the text
--- size changes: each tree caches measured heights from the old fonts.
--- @function rebuild_all()
function screen.rebuild_all()
    for _, inst in ipairs(screen.stack) do
        if inst._rebuild then inst:_rebuild() end
    end
    screen.dirty = true
end

--- Invalidate.
--- @function invalidate()
function screen.invalidate()
    screen.dirty = true
end

-- ---------------------------------------------------------------------------
-- Input handling
-- ---------------------------------------------------------------------------

-- Guard against one press popping several screens. Key-repeat events
-- (key["repeat"], a held key) may pop at most once per pop_cooldown_ms,
-- so holding Back walks out one screen at a time instead of emptying the
-- stack. Separate presses only need pop_min_gap_ms between them: that
-- absorbs contact bounce without making the user wait between two
-- deliberate Back taps (issue #669; the old 500 ms gate applied to every
-- press and swallowed the second tap).
screen.last_pop_time = 0
screen.pop_cooldown_ms = 500
screen.pop_min_gap_ms = 60

-- True when a pop triggered by `key` should be ignored because the
-- previous pop was too recent.
function screen._pop_too_soon(key, now)
    local gap = (key and key["repeat"]) and screen.pop_cooldown_ms
        or screen.pop_min_gap_ms
    return now - screen.last_pop_time < gap
end

--- Wakelock API: any non-nil tag in screen._wakelocks pins the idle
--- ladder at stage 0. Use this for foreground actions that need the
--- display alive (file transfers in progress, audio recording, etc.).
--- Releasing the same tag clears it; the next idle tick re-evaluates.
--- @function acquire_wakelock(tag)
function screen.acquire_wakelock(tag)
    if not tag then return end
    screen._wakelocks[tag] = true
    if screen.idle_stage ~= 0 then
        -- Pretend the user just touched the device so the ladder
        -- unwinds via the same path as a real wake.
        screen.notify_input()
    end
end

--- Release wakelock.
--- @function release_wakelock(tag)
function screen.release_wakelock(tag)
    if not tag then return end
    -- Releasing a tag that was never acquired must be a no-op: file
    -- transfer's early-fail paths (key-derivation failure, AP-start
    -- failure, OFFER undelivered) post `file/error` before any
    -- `file/progress`, so the subscriber on file/error would otherwise
    -- silently reset the user's idle countdown on every such failure.
    if screen._wakelocks[tag] == nil then return end
    screen._wakelocks[tag] = nil
    -- Restart the idle countdown from the release moment. Without
    -- this, last_input_time stays frozen at whenever the user last
    -- touched the device before acquiring the wakelock; a long-held
    -- wakelock (e.g. a multi-minute file transfer) would then make
    -- the next update() tick see an idle_s already past
    -- ss_timeout + disp_off_delay*60 and jump straight to stage 3
    -- with no dim or screensaver in between.
    screen.last_input_time = ez.system.millis()
end

local _prev_recording = false
local function _wakelocks_held()
    for _ in pairs(screen._wakelocks) do return true end
    -- Implicit wakelock: audio recording in progress (ez.audio.record,
    -- e.g. from a package). A capture may run unattended, and blanking
    -- the panel mid-capture would hide its progress.
    local recording = ez.audio and ez.audio.is_recording and ez.audio.is_recording() or false
    -- Falling edge: capture just ended. Restart the idle countdown so
    -- the next update() tick doesn't see an idle_s already past
    -- ss_timeout + disp_off_delay*60 and jump straight to panel-off.
    -- Mirrors the explicit release_wakelock() behaviour.
    if _prev_recording and not recording then
        screen.last_input_time = ez.system.millis()
    end
    _prev_recording = recording
    return recording
end

-- Restore the LCD backlight to the user's stored brightness, or to
-- the value cached when we first started dimming. Either way, idempotent.
local function _restore_brightness()
    -- Stage 3 put the LCD controller to sleep; wake it before the
    -- backlight comes back so the first frame is not shown on a dark panel.
    if ez.display.set_sleep then ez.display.set_sleep(false) end
    -- Stage 3 also put the touch controller to sleep. Waking it takes
    -- about 50 ms, less than the panel's own wake; a no-op when awake.
    if ez.touch and ez.touch.set_sleep then ez.touch.set_sleep(false) end
    if screen._normal_brightness then
        ez.display.set_brightness(screen._normal_brightness)
        screen._normal_brightness = nil
    else
        local b = tonumber(ez.storage.get_pref("screen_bright", 200)) or 200
        ez.display.set_brightness(b)
    end
end

-- Keyboard backlight auto-off. The light (pref kb_backlight, 0..255,
-- default 0 = never lit) comes on at that level on any input and goes off
-- again kb_bl_secs seconds (default 10, 0 = stay lit) after the last one.
-- The screensaver turns it off too and clears _kb_lit, so the next input
-- lights it again. Each set_backlight is an I2C write to the keyboard MCU,
-- so the state is tracked here and only changes are sent.
screen._kb_lit = false
screen._kb_lit_at = 0
screen._kb_off_ms = 10000

--- Light the keyboard backlight at the user's level after an input and
--- restart its auto-off timer. Called by notify_input().
--- @function kb_light_wake()
function screen.kb_light_wake()
    screen._kb_lit_at = ez.system.millis()
    if screen._kb_lit then return end
    local level = tonumber(ez.storage.get_pref("kb_backlight", 0)) or 0
    if level <= 0 then return end
    screen._kb_off_ms = (tonumber(ez.storage.get_pref("kb_bl_secs", 10)) or 10) * 1000
    ez.keyboard.set_backlight(level)
    screen._kb_lit = true
end

-- Turn the keyboard light off once kb_bl_secs have passed without input.
local function kb_light_tick(now)
    if screen._kb_lit and screen._kb_off_ms > 0
            and now - screen._kb_lit_at >= screen._kb_off_ms then
        ez.keyboard.set_backlight(0)
        screen._kb_lit = false
    end
end

--- Call fn once on the next user input (key, trackball or touch; anything
--- that reaches screen.notify_input()). Used by code that pauses itself
--- while the device is left alone and wants to resume on first use.
--- @function once_on_input(fn)
function screen.once_on_input(fn)
    local hooks = screen._input_hooks
    if not hooks then
        hooks = {}
        screen._input_hooks = hooks
    end
    hooks[#hooks + 1] = fn
end

--- Reset the idle timer and, if the screensaver is currently up,
--- dismiss it. Returns true when the screensaver was just dismissed
--- so the caller can swallow the originating event (key or touch) --
--- a tap that wakes the device should not also activate whatever sat
--- under the overlay. Called from the keyboard path here and from
--- ezui/touch_input.lua's on_down/move/up.
--- @function notify_input()
function screen.notify_input()
    screen.last_input_time = ez.system.millis()
    screen.kb_light_wake()
    -- WiFi modem sleep steps aside while the device is being used.
    local wp = package.loaded["services.wifi_power"]
    if wp and wp.on_input then wp.on_input() end
    -- One-shot listeners (screen.once_on_input), e.g. the Desktop
    -- restarting its paused wallpaper.
    local hooks = screen._input_hooks
    if hooks then
        screen._input_hooks = nil
        for i = 1, #hooks do
            local ok, err = pcall(hooks[i])
            if not ok then ez.log("[screen] input hook: " .. tostring(err)) end
        end
    end
    -- Any non-zero stage clamped the LCD backlight (stage 1 dim,
    -- stage 2 screensaver-active, stage 3 panel off), so restoring
    -- on wake has to cover all three. Excluding stage 2 here would
    -- leave the LCD pinned at ss_bright after the key press that
    -- dismisses the screensaver, since ss.stop() only restores the
    -- keyboard backlight.
    local was_dim_or_off = (screen.idle_stage ~= 0)
    if was_dim_or_off then
        _restore_brightness()
        screen.dirty = true
    end
    screen.idle_stage = 0
    local ss = mod("ezui.screensaver")
    local ss_ok = ss ~= nil
    if ss_ok and ss.is_active() then
        ss.stop()
        screen.dirty = true
        return true
    end
    -- Treat a wake from dim or panel-off as a "swallow this input"
    -- event too: a tap to wake shouldn't also click whatever sat
    -- under the finger.
    return was_dim_or_off
end

-- Keys queued by the on-screen action palette. Each entry is
-- { key = <key table>, after = <optional function run after the key> };
-- they are consumed by handle_input ahead of the physical keyboard.
screen._injected = {}

--- Queue a synthetic key press as if it came from the keyboard. Used by
--- the accessibility action palette; `after` (optional) runs once the key
--- has been handled.
--- @function inject_key(key, after)
function screen.inject_key(key, after)
    local k = { valid = true, shift = false, ctrl = false, alt = false, fn = false }
    for name, v in pairs(key) do k[name] = v end
    screen._injected[#screen._injected + 1] = { key = k, after = after }
    screen.dirty = true
end

--- Open the accessibility action palette (no-op unless enabled and not
--- already open or locked).
--- @function open_palette()
function screen.open_palette()
    local acc = require("services.accessibility")
    if not acc.osk_on() then return false end
    local lk = mod("services.lockscreen")
    local lk_ok = lk ~= nil
    if lk_ok and lk and lk.is_locked() then return false end
    local inst = screen.peek()
    local def = require("screens.dialog.action_palette")
    if not inst or inst._def == def or inst._def == require("screens.dialog.osk_chars") then
        return false
    end
    screen.push(screen.create(def, def.initial_state()))
    return true
end

-- Process one key event (physical or injected). Returns true when the
-- key was consumed.
local function handle_key_event(key)
    -- Accessibility stage 1: Lua-side key_map targets (arrows, menu, focus).
    -- Runs first so a remapped key can still form the global chords
    -- below.
    local acc = require("services.accessibility")
    key = acc.translate_raw(key)

    -- Global input lock. Shift+Alt+L locks, Shift+Alt+U unlocks. Both
    -- chords are recognised before notify_input / screensaver so a
    -- locked device can still be unlocked even when the screensaver
    -- is up; the unlock chord wakes the screen *and* clears the lock
    -- in one keypress. While locked, every other key is swallowed
    -- here -- handle_input returns true so update() keeps draining
    -- the input queue but no screen sees the press.
    -- Recognise the chord on either case: the on-device matrix path
    -- uppercases letters when shift is held (keyboard.cpp:704), while
    -- the remote-control injection path passes the raw char through
    -- verbatim plus the shift flag, so accept both 'L'/'l' and 'U'/'u'.
    local input_lock = require("services.input_lock")
    if key.alt and key.shift and key.character then
        local ch = key.character
        if ch == "S" or ch == "s" then
            screen.notify_input()
            require("services.sos").open()
            return true
        end
        if ch == "L" or ch == "l" then
            input_lock.set(true)
            screen.notify_input()
            screen.dirty = true
            return true
        elseif ch == "U" or ch == "u" then
            input_lock.set(false)
            screen.notify_input()
            screen.dirty = true
            return true
        end
    end
    if input_lock.is_locked() then
        return true  -- swallow; only the unlock chord above gets through
    end

    -- Reset idle timer + dismiss-and-consume any active screensaver.
    if screen.notify_input() then
        return true  -- consume the key that woke the screen
    end

    -- Toast key handling: Alt+ENTER on a toast with an attached
    -- action invokes it (and consumes the key so the underlying
    -- screen doesn't also receive an Alt+ENTER chord). Bare ENTER --
    -- and any other key -- just dismisses passively, letting the
    -- press flow through. The Alt gate prevents an accidental ENTER
    -- (e.g. confirming a dialog under the toast) from triggering a
    -- destructive action like a reboot.
    if screen.toast then
        local t = screen.toast
        if t.action and type(t.action.on_press) == "function"
               and key.special == "ENTER" and key.alt then
            screen.activate_toast()
            return true  -- consumed
        end
        -- While the user is typing, keys belong to the text: a toast
        -- that vanished on the next letter could never be read. It
        -- expires on its own timer instead.
        local cur = screen.peek()
        local typing = focus.editing or (cur and cur._def and cur._def.text_entry)
        local text_key = key.character ~= nil or key.special == "BACKSPACE"
            or key.special == "ENTER"
        if not (typing and text_key) then screen.dismiss_toast() end
    end

    local inst = screen.peek()
    if not inst then return false end

    -- Global lock chord: Shift+Alt+K locks the device immediately when
    -- the lockscreen mode is set. Runs before focus.handle_key so a
    -- text field can't swallow the chord. No-op when the lockscreen
    -- is already on top. Uses Shift+Alt per CLAUDE.md's reservation
    -- of Alt+Shift combos for system-level global chords (the input
    -- lock toggle uses Shift+Alt+L / Shift+Alt+U, hence K here).
    if key.alt and key.shift and key.character
           and (key.character == "k" or key.character == "K") then
        local lk = mod("services.lockscreen")
        local lk_ok = lk ~= nil
        if lk_ok and lk and lk.is_armed() and not lk.is_locked() then
            lk.lock()
            return true
        end
    end

    -- Global accessibility chord: Shift+Alt+A opens Settings ->
    -- Accessibility from anywhere, so the input fallbacks can be
    -- reached without the trackball or touchscreen. Sticky modifiers
    -- let it be typed one key at a time.
    if key.alt and key.shift and key.character
           and (key.character == "a" or key.character == "A") then
        -- Never open it over a locked session: the lockscreen must stay
        -- the only thing reachable until it is unlocked.
        local lk = mod("services.lockscreen")
        local lk_ok = lk ~= nil
        local locked = lk_ok and lk and lk.is_locked()
        local def = require("screens.settings.accessibility_settings")
        if not locked and inst._def ~= def then
            screen.push(screen.create(def, def.initial_state and def.initial_state() or {}))
        end
        return true
    end

    -- Quick settings sheet (issue #392): Shift+Alt+Q from any screen.
    -- Not over a locked session, and not twice on top of itself.
    if key.alt and key.shift and key.character
           and (key.character == "q" or key.character == "Q") then
        local lk = mod("services.lockscreen")
        local locked = lk and lk.is_locked()
        local def = require("screens.dialog.quick_settings")
        if not locked and inst._def ~= def then
            screen.push(screen.create(def, def.initial_state()))
        end
        return true
    end

    -- On-screen action palette: Shift+Alt+O, or a key mapped to PALETTE.
    if key.special == "PALETTE"
            or (key.alt and key.shift and key.character
                and (key.character == "o" or key.character == "O")) then
        screen.open_palette()
        return true
    end

    -- Accessibility stage 2: letter keys standing in for the trackball
    -- (nav_keys preset), then the pseudo keys that move focus linearly
    -- regardless of what the focused widget does with arrows.
    if inst._fault then return handle_fault_key(inst, key) end

    key = acc.translate_nav(key, inst)
    if key.special == "FOCUS_NEXT" or key.special == "FOCUS_PREV" then
        if focus.editing then focus.exit_edit() end
        if key.special == "FOCUS_NEXT" then focus.next() else focus.prev() end
        screen.dirty = true
        return true
    end

    -- Global menu key: Alt+M (also sent by a tap on the top bar "more"
    -- icon). A screen that defines menu(self) gets its actions sheet
    -- before its own handle_key runs, so games and other screens that
    -- answer "handled" to every key cannot swallow the chord. Skipped
    -- while a text field is being edited, which gets the key as typed.
    if not focus.editing and is_menu_chord(key) and screen.open_menu(inst) then
        screen.dirty = true
        return true
    end

    local ok_key, result = pcall(focus.handle_key, key, inst)
    if not ok_key then
        screen.fault(inst, "key", result)
        return true
    end

    -- Late Alt+M: for a screen whose handlers left the chord unclaimed.
    -- Normally the early check above already opened the menu.
    if result == nil and is_menu_chord(key) and screen.open_menu(inst) then
        result = "handled"
    end

    if result == "pop" then
        local now = ez.system.millis()
        if screen._pop_too_soon(key, now) then
            -- Swallow: a held key repeating, or contact bounce
            return true
        end
        screen.last_pop_time = now
        screen.pop()
    elseif result == "handled" then
        screen.dirty = true
    end

    return true
end

--- Handle input.
--- @function handle_input()
function screen.handle_input()
    local key, after
    local inj = table.remove(screen._injected, 1)
    if inj then
        key, after = inj.key, inj.after
    else
        key = ez.keyboard.read()
    end
    if not key or not key.valid then return false end
    screen._pass_busy = true
    -- A key or trackball event stops a touch fling at once.
    local ti = mod("ezui.touch_input")
    if ti and ti.stop_fling then ti.stop_fling() end
    local handled = handle_key_event(key)
    -- Keys move focus and edit text; let the UI snapshot catch up.
    local ur = mod("services.ui_restore")
    if ur then ur.note_state() end
    if after then
        local ok, err = pcall(after)
        if not ok then ez.log("[Screen] inject follow-up failed: " .. tostring(err)) end
    end
    return handled
end

-- ---------------------------------------------------------------------------
-- Rendering
-- ---------------------------------------------------------------------------

--- Render.
--- @function render()
function screen.render()
    if not screen.dirty then return end

    local now = ez.system.millis()
    if now - screen.last_render < screen.frame_interval then return end

    -- Clear the dirty flag BEFORE drawing so that animated nodes (e.g.
    -- the pulsing desktop icon) can call screen.invalidate() inside
    -- their draw handler to request the next frame without being
    -- immediately overwritten when this function returns.
    screen.dirty = false
    screen.last_render = now

    local d = ez.display

    -- Screensaver: the radar is opaque and covers the whole screen, so it
    -- replaces the screen content instead of drawing over it. Its own
    -- frame timer decides when to redraw (screensaver.wants_frame()).
    local ss = mod("ezui.screensaver")
    local ss_ok = ss ~= nil
    if ss_ok and ss.is_active() then
        -- Dirty may come from elsewhere (toast, a screen's update()); only
        -- redraw the radar when its own timer is due.
        if not ss.wants_frame(now) then return end
        ss.draw(d)
        screen._draw_toast(d)
        screen._draw_lock_overlay(d)
        d.flush()
        -- Not marked busy: a busy pass makes the main loop raise the CPU
        -- clock to 240 MHz for half a second, which at the saver's frame
        -- rates would keep the clock high for as long as it is up. The
        -- radar draws fine at the idle clock, and update() reports the
        -- time to the saver's next frame as the wait. screen._saver_boost
        -- (test-only, for power measurements) restores the boost.
        if screen._saver_boost then screen._pass_busy = true end
        return
    end

    local inst = screen.peek()
    if not inst then
        d.fill_rect(0, 0, theme.SCREEN_W, theme.SCREEN_H, theme.color("BG"))
        d.flush()
        screen._pass_busy = true
        return
    end

    -- Ensure no stale clip rect from previous frame
    d.clear_clip_rect()
    -- Hint bar tap targets are re-recorded by this frame's draw.
    local dlm = mod("ezui.dl")
    if dlm then dlm._hint_hits = {}; dlm._hint_overflow = {} end

    -- Clear background
    d.fill_rect(0, 0, theme.SCREEN_W, theme.SCREEN_H, theme.color("BG"))

    -- Draw the node tree into the content area below the global status bar
    local ax, ay, aw, ah = screen.content_area(inst)
    -- A dl_top_bar with a back chevron inside the top screen's own tree
    -- (fullscreen screens such as the Menu) records its tap target here
    -- during the draw below; see screen.note_tree_back().
    screen._drawing_inst = inst
    screen._tree_back_w, screen._tree_back_h = nil, nil
    if inst._fault then
        screen._draw_fault(d, inst, ax, ay, aw, ah)
    elseif inst._tree then
        -- Screens drawn over a dark wallpaper (`dark_surface = true`, the
        -- Desktop) keep the dark palette in every theme so their text and
        -- bars stay readable; toasts and overlays below follow the theme.
        local ok, err
        if inst._def and inst._def.dark_surface then
            ok, err = pcall(theme.with_palette, "dark", node.draw,
                inst._tree, d, ax, ay, aw, ah)
        else
            ok, err = pcall(node.draw, inst._tree, d, ax, ay, aw, ah)
        end
        if not ok then
            d.clear_clip_rect()
            screen.fault(inst, "draw", err)
            -- Paint over the half-drawn frame now so the card shows
            -- without waiting for another pass.
            d.fill_rect(ax, ay, aw, ah, theme.color("BG"))
            screen._draw_fault(d, inst, ax, ay, aw, ah)
        end
    end

    -- Draw the global status bar on top (unless the screen opted out)
    if not (inst._def and inst._def.fullscreen) then
        local translucent = inst._def and inst._def.transparent_status
        local extras = nil
        if inst._def and inst._def.status_extras then
            local ok, res = pcall(inst._def.status_extras, inst)
            if ok then extras = res end
        end
        screen._draw_status_bar(d, inst.title, translucent, extras,
            screen.has_menu(inst), not screen.back_allowed(inst))
    else
        screen.back_hit_w, screen.more_hit_x = screen._tree_back_w, nil
        screen.back_hit_h = screen._tree_back_h
    end
    screen._drawing_inst = nil

    -- Enlarged focused-control readout (accessibility focus_detail).
    screen._draw_focus_detail(d)

    -- Fullscreen back tab (touch_input), shown after the first touch.
    local ti_hint = mod("ezui.touch_input")
    if ti_hint and ti_hint.render_back_hint then ti_hint.render_back_hint(d) end

    -- Toast on top of everything else so it's visible from any screen.
    screen._draw_toast(d)

    -- Mouse-mode cursor: rendered last so it floats above every
    -- screen. No-op when the mode is off.
    local touch_input = mod("ezui.touch_input")
    local ok_ti = touch_input ~= nil
    if ok_ti and touch_input.render_cursor then
        touch_input.render_cursor(d)
    end

    -- Input-lock banner sits above even the mouse cursor: while
    -- locked, the cursor can't be moved anyway, and the banner is
    -- the user's only affordance for getting out of the lock.
    screen._draw_lock_overlay(d)

    d.flush()
    screen._pass_busy = true
    local ur = mod("services.ui_restore")
    if ur then ur.on_frame(now) end
    local oc = mod("services.ota_confirm")
    if oc then oc.on_frame(screen.stack) end
end

-- ---------------------------------------------------------------------------
-- Main loop step (called every frame)
-- ---------------------------------------------------------------------------

--- Run one pass of the screen manager: input, idle ladder, status bar,
--- the top screen's update() and rendering. Returns how many ms the
--- caller may wait before the next pass: 0 when this pass read input or
--- drew a frame, otherwise the time until the next frame is due when a
--- redraw is pending, or a large value when nothing is pending (the C++
--- loop caps the wait).
--- @function update()
--- @return Milliseconds the main loop may idle before the next pass
function screen.update()
    screen._pass_busy = false
    -- Wire up the notifications -> toast subscription on the first
    -- frame, when ez.bus is guaranteed to be live.
    ensure_toast_subscribed()
    ensure_wakelock_subscribed()

    -- Fail closed: while the session is locked the lockscreen must be the
    -- top screen. Covers a boot that errored before pushing it and any
    -- screen pushed over it, so input never reaches what sits below.
    do
        local lk = mod("services.lockscreen")
        if lk and lk.is_locked() and #screen.stack > 0 then
            local def = mod("screens.tools.lockscreen")
            local top = screen.peek()
            if def and top and top._def ~= def then
                screen.push(screen.create(def, def.initial_state and def.initial_state() or {}))
            end
        end
    end

    -- Drain all pending input
    while screen.handle_input() do end

    -- Debounced UI snapshot write (services.ui_restore); a no-op unless
    -- the stack or a screen's state changed.
    do
        local ur = mod("services.ui_restore")
        if ur then ur.tick(ez.system.millis(), screen.stack, focus.index) end
    end

    -- Accessibility status tag. Polled every frame (not in the 5 s
    -- status poll) because a sticky-modifier tap changes the latch
    -- without producing a key event.
    local acc = mod("services.accessibility")
    local acc_ok = acc ~= nil
    if acc_ok then
        acc.poll_guard()
        local tag = acc.status_tag()
        if tag ~= screen.status.input_tag then
            screen.status.input_tag = tag
            screen.dirty = true
        end
    end

    -- Idle ladder: dim -> screensaver -> panel-off.
    --
    -- Stage transitions are evaluated against the screensaver timeout
    -- (the existing `ss_timeout` pref, seconds, 0 disables the whole
    -- ladder). Stage 1 ramps brightness down a configurable lead time
    -- before the screensaver kicks in; stage 2 is the existing
    -- screensaver overlay; stage 3 turns the backlight off entirely
    -- after `disp_off_delay` minutes past the screensaver fire.
    --
    -- A held wakelock pins the ladder at stage 0 regardless of
    -- timeout. Bus subscribers below wire file_transfer / audio
    -- recording into the wakelock table so foreground activity
    -- doesn't get blanked mid-transfer.
    local panel_off = false
    do
        local lp = ladder_prefs(ez.system.millis())
        local timeout = lp.timeout
        if timeout > 0 and screen.last_input_time > 0
                and not _wakelocks_held() then
            local idle_s = (ez.system.millis() - screen.last_input_time) / 1000
            local predim_lead = lp.autodim and screen.predim_lead_default or 0
            local off_delay_min = lp.off_delay
            local off_at_s = (off_delay_min > 0)
                and (timeout + off_delay_min * 60) or nil

            local ss2 = mod("ezui.screensaver")

            local ss_ok2 = ss2 ~= nil

            -- Stage 3: panel off (latest, so check first).
            if off_at_s and idle_s >= off_at_s then
                if screen.idle_stage ~= 3 then
                    if not screen._normal_brightness then
                        screen._normal_brightness = tonumber(
                            ez.storage.get_pref("screen_bright", 200)) or 200
                    end
                    ez.display.set_brightness(0)
                    -- Backlight 0 alone leaves the ST7789 scanning its
                    -- frame memory; DISPOFF + SLPIN stops that too.
                    if ez.display.set_sleep then ez.display.set_sleep(true) end
                    -- The touch controller sleeps with the panel (about
                    -- 3 mA). A touch then no longer wakes the screen;
                    -- keys and the trackball do. _restore_brightness()
                    -- wakes it again.
                    if ez.touch and ez.touch.set_sleep then ez.touch.set_sleep(true) end
                    screen.idle_stage = 3
                end
                panel_off = true

            -- Stage 2: screensaver firing.
            elseif idle_s >= timeout then
                if ss_ok2 and not ss2.is_active() then
                    local ss_bright_pct = tonumber(
                        ez.storage.get_pref("ss_bright", 30)) or 30
                    if not screen._normal_brightness then
                        screen._normal_brightness = tonumber(
                            ez.storage.get_pref("screen_bright", 200)) or 200
                    end
                    local clamped = math.floor(
                        screen._normal_brightness * ss_bright_pct / 100)
                    if clamped < 30 then clamped = 30 end
                    ez.display.set_brightness(clamped)
                    ss2.start()
                    -- Session lockscreen (issue #119): arm the lock
                    -- as soon as the screensaver starts. The
                    -- lockscreen sits under the screensaver overlay
                    -- so the user wakes into the unlock prompt.
                    local lk = mod("services.lockscreen")
                    local lk_ok = lk ~= nil
                    if lk_ok and lk then lk.maybe_lock("idle") end
                end
                screen.idle_stage = 2

            -- Stage 1: pre-dim before screensaver. Skip when the
            -- screensaver timeout is shorter than the lead -- the
            -- dim stage only makes sense as a chain ahead of the
            -- screensaver, never coincident with it or earlier.
            elseif predim_lead > 0 and timeout > predim_lead
                    and idle_s >= (timeout - predim_lead) then
                if screen.idle_stage ~= 1 then
                    if not screen._normal_brightness then
                        screen._normal_brightness = tonumber(
                            ez.storage.get_pref("screen_bright", 200)) or 200
                    end
                    local ss_bright_pct = tonumber(
                        ez.storage.get_pref("ss_bright", 30)) or 30
                    local dimmed = math.floor(
                        screen._normal_brightness * ss_bright_pct / 100)
                    if dimmed < 30 then dimmed = 30 end
                    ez.display.set_brightness(dimmed)
                    screen.idle_stage = 1
                end
            end
        end
    end

    -- Auto light sleep (issue #309, pref `light_sleep`, default on), also
    -- with the screen on: the backlight PWM keeps running in light sleep.
    -- Not while the GPS receiver is powered (its UART data would be lost while asleep) or a
    -- wakelock is held. C++ further blocks it while USB is connected to a
    -- host, WiFi is on, the radio transmits or audio plays. The wait cap is
    -- the longest the loop sleeps without a Lua deadline or timer: 100 ms
    -- with the panel on (the touch safety poll), 1000 ms with it off.
    -- Input does not wait for it: the keyboard scan task (20 ms, 50 ms
    -- with the panel off), the trackball, touch and radio pins all wake
    -- the loop themselves.
    do
        local want = false
        if _ladder.light_sleep then
            local gps = mod("services.gps")
            -- GPS sleeps on demand (#327): only a powered receiver blocks it.
            want = not (gps and gps.is_powered()) and not _wakelocks_held()
        end
        local cap = panel_off and 1000 or 100
        if (want ~= screen._light_sleep or cap ~= screen._light_sleep_cap)
                and ez.system.set_light_sleep then
            screen._light_sleep = want
            screen._light_sleep_cap = cap
            ez.system.set_light_sleep(want, cap)
        end
    end

    kb_light_tick(ez.system.millis())

    -- Refresh global status bar state (throttled internally)
    screen.update_status()

    -- Advance a touch fling (momentum scroll). While it runs the wait
    -- below is capped at one frame; once it stops nothing is polled.
    local flinging = false
    do
        local ti = mod("ezui.touch_input")
        if ti and ti.tick_fling then flinging = ti.tick_fling(ez.system.millis()) end
    end

    -- Call screen's update method if it exists (for polling/animations)
    local inst = screen.peek()
    if inst and inst.update and not inst._fault then
        guarded(inst, "update", "update")
        -- Screens whose update() advances one fixed step per call
        -- (games) set `continuous = true`, so the loop never idles
        -- under them and their speed stays what it was.
        if inst._def and inst._def.continuous then screen._pass_busy = true end
    end

    -- Saver frame timer: ~1 fps idle, ~8 fps while something animates.
    do
        local ss3 = mod("ezui.screensaver")
        local ss_ok3 = ss3 ~= nil
        if ss_ok3 and not panel_off and ss3.is_active() and ss3.wants_frame(ez.system.millis()) then
            screen.dirty = true
        end
    end

    -- Stage 3: backlight is off, skip the render path entirely so the
    -- panel keeps the framebuffer it already had and the CPU stops
    -- driving SPI. The next notify_input() re-enables both.
    if not panel_off then
        screen.render()
    end

    if screen._pass_busy then return 0 end
    local now = ez.system.millis()
    local wait = 1000
    if screen.dirty and not panel_off then
        wait = math.min(wait, screen.frame_interval - (now - screen.last_render))
    end
    -- A screen with update() is polled every `update_ms` (def field,
    -- default one frame); between polls the main loop is skipped.
    if inst and inst.update and not inst._fault then
        local every = (inst._def and inst._def.update_ms) or screen.frame_interval
        wait = math.min(wait, every)
    end
    if flinging then
        wait = math.min(wait, screen.frame_interval - (now - screen.last_render))
    end
    -- A sticky modifier latches in the keyboard driver without a key
    -- event, so the status tag above only notices it by polling. With
    -- sticky modifiers on, poll every 50 ms; otherwise nothing here needs
    -- a pass more often than once a second.
    if acc_ok and acc.sticky and acc.sticky() and not panel_off then
        wait = math.min(wait, 50)
    end
    -- Not at stage 3: render() is skipped there, so the saver's next_due
    -- never advances and next_frame_in() would report 0 on every pass,
    -- spinning the loop flat out (no wait, no light sleep) with the
    -- backlight off. That made panel-off draw more current than the
    -- screensaver.
    local ss4 = (not panel_off) and mod("ezui.screensaver") or nil
    if ss4 and ss4.next_frame_in then
        local w = ss4.next_frame_in(now)
        if w then wait = math.min(wait, w) end
    end
    return wait > 0 and wait or 0
end

return screen
