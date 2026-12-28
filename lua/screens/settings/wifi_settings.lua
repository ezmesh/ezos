-- WiFi settings: scan, connect, persist.
--
-- Saves the last successfully-connected SSID/password into prefs
-- (wifi_ssid / wifi_password) so boot.lua can auto-reconnect on
-- startup. Only one network is remembered at a time -- multi-network
-- profiles can be layered on later if needed.
--
-- ez.wifi.scan() is synchronous (~2-3 s). The scan path shows a
-- "Scanning..." line and lets the call block; the scheduler still
-- runs other tasks during the freeze, so the radio / mesh stay alive.

local ui     = require("ezui")
local dl       = require("ezui.dl")
local theme    = require("ezui.theme")
local node_mod = require("ezui.node")
local text_mod = require("ezui.text")
local dialog = require("ezui.dialog")

local WiFi = { title = "Wi-Fi" }

local PREF_SSID = "wifi_ssid"
local PREF_PASS = "wifi_password"

-- Signal judged as one word for the badge, with the badge tone.
local function rssi_word(rssi)
    if rssi == nil or rssi == 0 then return "NONE", "muted" end
    if rssi >= -67 then return "GOOD", "accent" end
    if rssi >= -75 then return "OK", "amber" end
    return "WEAK", "red"
end

local function dbm(rssi)
    -- Cozette's minus sign; dl.mono_text maps it to "-" in Large text.
    return "\u{2212}" .. tostring(math.abs(math.floor(rssi or 0))) .. " dBm"
end

-- Inline metadata separator, same as dl.meta().
local DOT = " | "

-- Network row per the Wi-Fi board: icon tile, name over a mono detail
-- line, and a signal badge (or a short mono value) on the right.
node_mod.register("wifi_net_row", {
    focusable = true,
    measure = function(n, max_w)
        return max_w, theme.M.ROW2_H
    end,
    draw = function(n, d, x, y, w, h)
        if n._focused then dl.focus_box(d, x, y, w, h, 2) end
        local ts = theme.M.TILE
        dl.icon_tile(d, n.icon or "wifi", x + 8, y + (h - ts) // 2, false, ts)
        local lx = x + 8 + ts + 8
        local rx = x + w - 8
        dl.font("mono")
        local fh = theme.font_height()
        if n.badge then
            local bw = theme.text_width(n.badge) + 6
            dl.badge(d, rx - bw, y + (h - fh - 1) // 2, n.badge, n.tone)
            rx = rx - bw - 8
        elseif n.value then
            local vw = theme.text_width(n.value)
            d.draw_text(rx - vw, y + (h - fh) // 2, n.value, dl.c("MUTED"))
            rx = rx - vw - 8
        end
        local avail = rx - lx
        dl.font("body")
        local bfh = theme.font_height()
        local ty = y + (h - bfh - fh - 2) // 2
        local t = n.title
        if theme.text_width(t) > avail then t = text_mod.truncate(t, avail) end
        d.draw_text(lx, ty, t, dl.c("TEXT"))
        dl.font("mono")
        local sub = dl.mono_text(n.sub or "")
        while #sub > 0 and theme.text_width(sub) > avail do sub = sub:sub(1, -2) end
        d.draw_text(lx, ty + bfh + 2, sub, dl.c("MUTED"))
    end,
    on_activate = function(n)
        if n.on_press then n.on_press() end
        return "handled"
    end,
})

-- Wraps a subtree so it is drawn but contributes no focusable nodes
-- (the focus walker only descends into `children`). Used to freeze the
-- list behind the forget sheet.
node_mod.register("wifi_inert", {
    measure = function(n, max_w, max_h)
        return node_mod.measure(n.inner, max_w, max_h)
    end,
    draw = function(n, d, x, y, w, h)
        node_mod.draw(n.inner, d, x, y, w, h)
    end,
})

-- Forget confirmation: translucent dim (dl.dim) over the screen and a bottom
-- sheet with Cancel / Forget. Left/Right move between the buttons;
-- Enter presses; Backspace (handled by the screen) cancels.
node_mod.register("wifi_forget_sheet", {
    focusable = true,
    measure = function(n, max_w, max_h)
        return max_w, max_h
    end,
    draw = function(n, d, x, y, w, h)
        dl.dim(d, x, y, w, h)
        dl.font("dialog")
        local tfh = theme.font_height()
        dl.font("sec")
        local sfh = theme.font_height()
        local bh = theme.M.BTN_H
        local sh = 10 + tfh + 4 + sfh + 12 + bh + 10
        local sy = y + h - sh
        dl.shadow(d, x, sy, w, sh + 6, 5, 5, true)
        dl.ring(d, x, sy, w, sh + 6, 5, dl.c("LINE"), dl.c("S1"), 1)
        local tx = x + 12
        dl.font("dialog")
        local title = text_mod.truncate(n.title, w - 24)
        d.draw_text(tx, sy + 10, title, dl.c("TEXT"))
        dl.font("sec")
        d.draw_text(tx, sy + 10 + tfh + 4, n.body, dl.c("MUTED"))

        -- Buttons, right aligned: Cancel then Forget.
        dl.font("title")
        local labels = { "Cancel", "Forget" }
        local widths = {}
        local total = 0
        for i, l in ipairs(labels) do
            widths[i] = theme.text_width(l) + 32
            total = total + widths[i]
        end
        local bx = x + w - 12 - total - 8
        local by = sy + sh - 10 - bh
        for i, l in ipairs(labels) do
            local bw = widths[i]
            if (n.sel or 1) == i then
                dl.focus_box(d, bx, by, bw, bh, 2)
            else
                dl.control(d, bx, by, bw, bh, 2)
            end
            dl.font("title")
            local col = i == 2 and dl.c("RED") or dl.c("TEXT")
            d.draw_text(bx + (bw - theme.text_width(l)) // 2,
                by + (bh - theme.font_height()) // 2, l, col)
            bx = bx + bw + 8
        end
    end,
    on_key = function(n, key)
        if key.special == "LEFT" or key.special == "UP" then
            n.sel = 1; require("ezui.screen").invalidate(); return "handled"
        elseif key.special == "RIGHT" or key.special == "DOWN" then
            n.sel = 2; require("ezui.screen").invalidate(); return "handled"
        end
        return nil
    end,
    on_activate = function(n)
        if (n.sel or 1) == 2 then n.on_forget() else n.on_cancel() end
        return "handled"
    end,
})

local function read_status()
    local connected = ez.wifi.is_connected and ez.wifi.is_connected() or false
    return {
        connected = connected,
        ssid      = connected and (ez.wifi.get_ssid and ez.wifi.get_ssid() or "") or "",
        ip        = connected and (ez.wifi.get_ip and ez.wifi.get_ip() or "") or "",
        rssi      = connected and (ez.wifi.get_rssi and ez.wifi.get_rssi() or 0) or 0,
    }
end

function WiFi.initial_state()
    local s = read_status()
    s.networks  = nil      -- nil = not scanned yet, {} = scanned and empty
    s.scanning  = false
    s.connecting_to = nil
    s.message   = nil
    return s
end

function WiFi:update()
    -- Poll connection status once a second so the screen reflects an
    -- async (re)connect without the user having to press anything.
    local now = ez.system.millis()
    if (now - (self._last_refresh or 0)) > 1000 then
        self._last_refresh = now
        local s = read_status()
        if s.connected ~= self._state.connected
           or s.ssid ~= self._state.ssid
           or s.rssi ~= self._state.rssi then
            self:set_state(s)
        end
    end
end

-- De-duplicate a raw scan list by SSID, keeping the strongest entry
-- per SSID, then sort strongest-first. Scans on a saturated band
-- typically return the same network multiple times (different BSSIDs
-- from mesh / band steering); a single row reads better.
local function dedupe_and_sort(list)
    local seen = {}
    local uniq = {}
    for _, net in ipairs(list) do
        if net.ssid and net.ssid ~= "" then
            local prev = seen[net.ssid]
            if not prev or net.rssi > prev.rssi then
                seen[net.ssid] = net
            end
        end
    end
    for _, net in pairs(seen) do uniq[#uniq + 1] = net end
    table.sort(uniq, function(a, b) return (a.rssi or -100) > (b.rssi or -100) end)
    return uniq
end

local function start_scan(self)
    -- Async kick-off + per-tick poll so the UI stays interactive
    -- across the 2-3 s sweep. ez.wifi.scan() (synchronous) is still
    -- available for scripts that want a one-shot, but we don't use
    -- it in the UI -- it freezes input and the title bar's spinner.
    if self._scan_timer then
        ez.system.cancel_timer(self._scan_timer)
        self._scan_timer = nil
    end
    self:set_state({ scanning = true, networks = nil, message = nil })
    require("ezui.screen").invalidate()

    if not (ez.wifi.scan_start and ez.wifi.scan_status and ez.wifi.scan_results) then
        -- Old firmware without the async bindings: fall back to the
        -- legacy blocking call so the UI at least still works.
        spawn(function()
            local list = ez.wifi.scan() or {}
            self:set_state({ networks = dedupe_and_sort(list), scanning = false })
        end)
        return
    end

    ez.wifi.scan_start()

    -- Poll on a 250 ms interval. The Arduino-ESP32 scan typically
    -- finishes in ~2 s, so 8-12 polls is normal; anything past 12 s
    -- we treat as a failure rather than a stuck UI.
    local started_ms = ez.system.millis()
    self._scan_timer = ez.system.set_interval(250, function()
        local status = ez.wifi.scan_status()
        if status == "running" then
            if ez.system.millis() - started_ms > 12000 then
                ez.system.cancel_timer(self._scan_timer)
                self._scan_timer = nil
                self:set_state({ scanning = false,
                    message = "Scan timed out" })
            end
            return
        end

        ez.system.cancel_timer(self._scan_timer)
        self._scan_timer = nil

        if status == "failed" then
            self:set_state({ scanning = false,
                message = "Scan failed" })
            return
        end

        local list = ez.wifi.scan_results() or {}
        self:set_state({ networks = dedupe_and_sort(list), scanning = false })
    end)
end

local function connect_to(self, ssid, password)
    self:set_state({ connecting_to = ssid, message = "Connecting to " .. ssid .. "..." })
    require("ezui.screen").invalidate()

    spawn(function()
        ez.wifi.connect(ssid, password or "")
        local ok = ez.wifi.wait_connected and ez.wifi.wait_connected(15) or false
        if ok then
            ez.storage.set_pref(PREF_SSID, ssid)
            ez.storage.set_pref(PREF_PASS, password or "")
            local s = read_status()
            s.connecting_to = nil
            s.message = "Connected. IP: " .. s.ip
            self:set_state(s)
        else
            self:set_state({
                connecting_to = nil,
                message = "Failed to connect to " .. ssid,
            })
        end
    end)
end

local function tap_network(self, net)
    if net.secure then
        dialog.prompt({
            title       = net.ssid,
            message     = "Password",
            password    = true,
            placeholder = "Wi-Fi password",
        }, function(pwd) connect_to(self, net.ssid, pwd) end)
    else
        connect_to(self, net.ssid, "")
    end
end

local function forget_current(self)
    ez.wifi.disconnect()
    ez.storage.set_pref(PREF_SSID, "")
    ez.storage.set_pref(PREF_PASS, "")
    self:set_state({
        connected = false, ssid = "", ip = "", rssi = 0,
        message = "Disconnected and forgotten.",
    })
end

function WiFi:build(state)
    local content = {}

    if state.connected then
        local word, tone = rssi_word(state.rssi)
        content[#content + 1] = ui.section("Connected")
        content[#content + 1] = {
            type  = "wifi_net_row",
            icon  = "wifi",
            title = dl.ascii(state.ssid),
            sub   = state.ip .. DOT .. dbm(state.rssi),
            badge = word, tone = tone,
        }
    else
        content[#content + 1] = ui.section("Not connected")
        local saved = ez.storage.get_pref(PREF_SSID, "")
        if saved and saved ~= "" then
            content[#content + 1] = ui.setting_help("Last used: " .. dl.ascii(saved))
        end
    end

    if state.message then
        content[#content + 1] = ui.setting_help(dl.ascii(state.message))
    end

    -- Idle power-off (services.wifi_power): a dropdown like the other
    -- one-of-N settings, with the explanation as help text below.
    local wp = require("services.wifi_power")
    local idle_labels, idle_cur = {}, 1
    for i, v in ipairs(wp.CHOICES) do
        idle_labels[i] = v <= 0 and "Never turn off when idle"
            or ("Turn off after " .. wp.label(v) .. " idle")
        if v == wp.minutes() then idle_cur = i end
    end
    content[#content + 1] = ui.setting_row(ui.dropdown(idle_labels, {
        value = idle_cur,
        on_change = function(idx)
            wp.set_minutes(wp.CHOICES[idx])
            self:set_state({})
        end,
    }))
    content[#content + 1] = ui.setting_help("Saves battery; it reconnects when needed.")

    -- Modem sleep (services.wifi_power, pref wifi_modem_slp).
    content[#content + 1] = ui.setting_row(ui.toggle("Wi-Fi power saving", wp.modem_sleep_enabled(), {
        on_change = function(v)
            wp.set_modem_sleep(v)
            self:set_state({})
        end,
    }), { gap = 4 })
    content[#content + 1] = ui.setting_help(
        "Lets the Wi-Fi radio doze while nothing uses the network. " ..
        "Turn it off if the connection becomes unreliable or the " ..
        "device restarts by itself.")

    -- Forget sits below the other rows, away from the network row, so
    -- a stray Enter on the connected network does not land on it.
    if state.connected then
        content[#content + 1] = ui.list_item({
            title       = "Forget network...",
            icon        = "trash",
            destructive = true,
            no_chevron  = true,
            on_press    = function() self:set_state({ forget = true }) end,
        })
    end

    content[#content + 1] = ui.section("Networks",
        state.networks and { count = #state.networks } or nil)
    content[#content + 1] = ui.list_item({
        title    = state.scanning and "Scanning..." or "Scan for networks",
        icon     = "search",
        on_press = function()
            if not state.scanning then start_scan(self) end
        end,
    })

    if state.networks then
        if #state.networks == 0 then
            content[#content + 1] = ui.setting_help("No networks found")
        else
            for _, net in ipairs(state.networks) do
                local here = state.connected and net.ssid == state.ssid
                local word, tone = rssi_word(net.rssi)
                content[#content + 1] = {
                    type  = "wifi_net_row",
                    icon  = net.secure and "lock" or "wifi",
                    title = dl.ascii(net.ssid),
                    sub   = dbm(net.rssi) .. DOT .. (net.secure and "secured" or "open"),
                    badge = here and "LIVE" or word,
                    tone  = here and "accent" or tone,
                    on_press = function() tap_network(self, net) end,
                }
            end
        end
    end

    local body = ui.vbox({ gap = 0, bg = "BG" }, {
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, content)),
        ui.hint_bar({ { "enter", "select" }, { "back", state.forget and "cancel" or "back" } }),
    })
    if not state.forget then return body end

    return ui.zstack({}, {
        { type = "wifi_inert", inner = body },
        {
            type = "wifi_forget_sheet",
            title = "Forget " .. dl.ascii(state.ssid) .. "?",
            body = "You'll need the password to reconnect.",
            sel = 1,
            on_cancel = function() self:set_state({ forget = false }) end,
            on_forget = function()
                self:set_state({ forget = false })
                forget_current(self)
            end,
        },
    })
end

function WiFi:on_enter()
    -- Opening WiFi settings reconnects after an idle power-off.
    require("services.wifi_power").need("wifi_screen")
end

function WiFi:on_exit()
    require("services.wifi_power").release("wifi_screen")
    -- Cancel an in-flight scan poll so we don't keep ticking after
    -- the user has navigated away.
    if self._scan_timer then
        ez.system.cancel_timer(self._scan_timer)
        self._scan_timer = nil
    end
end

function WiFi:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then
        if self._state.forget then
            self:set_state({ forget = false })
            return "handled"
        end
        return "pop"
    end
    return nil
end

return WiFi
