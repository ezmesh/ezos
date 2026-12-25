-- Quick settings sheet (issue #392): the switches people flip most,
-- one press away. Opened by Shift+Alt+Q from any screen (handled in
-- ezui/screen.lua) and by `q` on the Desktop. Drawn as a bottom sheet
-- over the caller (screens.dialog.sheet). Alt+M lists the full
-- settings screens behind each row.
--
-- Rows: Wi-Fi, Bluetooth, screen brightness, Do Not Disturb, GPS mode,
-- UI sounds, battery and power tier, Lock now (only when a lockscreen
-- PIN or passphrase is set).

local ui    = require("ezui")
local sheet = require("screens.dialog.sheet")

local QS = { title = "Quick settings", fullscreen = true, back_hint = false, no_restore = true }

local GPS_LABELS = { "Off", "On demand", "Always on" }
local GPS_VALUES = { "off", "demand", "always" }

local function try(name)
    local ok, m = pcall(require, name)
    return ok and m or nil
end

local function wifi_connected()
    return ez.wifi and ez.wifi.is_connected and ez.wifi.is_connected() or false
end

local function saved_ssid()
    local s = ez.storage.get_pref("wifi_ssid", "")
    return (s ~= nil and s ~= "") and s or nil
end

-- Wi-Fi "on" reconnects to the saved network (the same thing boot
-- does); "off" disconnects and powers the radio down but keeps the
-- saved credentials, unlike Forget in Settings -> Wi-Fi.
local function set_wifi(on)
    if not ez.wifi then return end
    if on then
        local ssid = saved_ssid()
        if not ssid then return end
        if ez.wifi.set_power then ez.wifi.set_power(true) end
        ez.wifi.connect(ssid, ez.storage.get_pref("wifi_password", ""))
    else
        ez.wifi.disconnect()
        if ez.wifi.set_power then ez.wifi.set_power(false) end
    end
end

local function gps_index()
    local gps = try("services.gps")
    local mode = gps and gps.get_mode() or "off"
    for i, v in ipairs(GPS_VALUES) do if v == mode then return i end end
    return 1
end

local function battery_line()
    local pct = ez.system.get_battery_percent and ez.system.get_battery_percent()
    local power = try("services.power")
    local tier = power and power.current_mode and power.current_mode() or "normal"
    local s = pct and (tostring(math.floor(pct)) .. "%") or "Battery unknown"
    return s .. "  |  power: " .. tier
end

--- Fresh state snapshot; the sheet re-reads it on every open.
--- @function initial_state()
function QS.initial_state()
    local ble = try("services.ble_companion")
    local snd = try("services.ui_sounds")
    local lk  = try("services.lockscreen")
    local bright = tonumber(ez.storage.get_pref("screen_bright", 200)) or 200
    return {
        wifi    = wifi_connected(),
        ble     = ble and ble.is_enabled() or false,
        bright  = math.floor(bright * 100 / 255 + 0.5),
        dnd     = ez.storage.get_pref("dnd_manual", "0") == "1"
                  or ez.storage.get_pref("dnd_manual", "0") == true,
        gps     = gps_index(),
        sound   = snd and snd.is_enabled() or false,
        lockable = lk and lk.is_armed() or false,
    }
end

function QS:build(state)
    local rows = {}
    local function add(n) rows[#rows + 1] = n end
    add(ui.padding({ 0, 0, 4, 0 }, ui.text_widget("QUICK SETTINGS", {
        font = "mono", color = "ACCENT" })))

    local ssid = saved_ssid()
    add(ui.toggle("Wi-Fi", state.wifi, {
        disabled = ssid == nil,
        on_change = function(v)
            set_wifi(v)
            state.wifi = v
        end,
    }))
    add(ui.text_widget(state.wifi and (ez.wifi.get_ssid and ez.wifi.get_ssid() or ssid or "")
        or (ssid and ("Saved: " .. ssid) or "No saved network (Alt+M -> Wi-Fi)"),
        { font = "ark10", color = "TEXT_MUTED" }))

    add(ui.toggle("Bluetooth", state.ble, {
        on_change = function(v)
            local ble = try("services.ble_companion")
            if not ble then return end
            local ok, err = ble.set_enabled(v)
            state.ble = v
            if not ok and err == "restart" then
                local n = try("services.notifications")
                if n then n.post({ title = "Bluetooth starts after a restart",
                                   source = "system" }) end
            end
        end,
    }))

    add(ui.slider({
        label = "Brightness",
        value = state.bright,
        min = 5, max = 100, step = 5,
        on_change = function(pct)
            state.bright = pct
            local level = math.max(10, math.floor(pct * 255 / 100 + 0.5))
            local power = try("services.power")
            if power and power.set_user_brightness then
                power.set_user_brightness(level)
            else
                ez.display.set_brightness(level)
                ez.storage.set_pref("screen_bright", level)
            end
        end,
    }))

    add(ui.toggle("Do Not Disturb", state.dnd, {
        on_change = function(v)
            ez.storage.set_pref("dnd_manual", v and "1" or "0")
            state.dnd = v
        end,
    }))

    add(ui.dropdown(GPS_LABELS, {
        label = "GPS",
        value = state.gps,
        on_change = function(idx)
            local gps = try("services.gps")
            if gps then gps.set_mode(GPS_VALUES[idx]) end
            state.gps = idx
        end,
    }))

    add(ui.toggle("UI sounds", state.sound, {
        on_change = function(v)
            local snd = try("services.ui_sounds")
            if snd then snd.set_enabled(v) end
            state.sound = v
        end,
    }))

    add(ui.info_row({ title = battery_line() }))

    if state.lockable then
        add(ui.button("Lock now", {
            on_press = function()
                require("ezui.screen").pop()
                local lk = try("services.lockscreen")
                if lk then lk.lock() end
            end,
        }))
    end

    return sheet.wrap(ui.scroll({ grow = 1 }, ui.vbox({ gap = 2 }, rows)),
        { { "Alt+M", "all settings" }, { "back", "close" } }, { tall = true })
end

-- Alt+M: jump to the full settings screen behind a row. The sheet is
-- replaced so Back from the settings screen returns to the caller.
local FULL = {
    { "Wi-Fi",          "screens.settings.wifi_settings" },
    { "Bluetooth",      "screens.settings.bluetooth" },
    { "Display",        "screens.settings.display_settings" },
    { "Notification settings", "screens.settings.notifications" },
    { "GPS",            "screens.settings.gps_settings" },
    { "Sound",          "screens.settings.sound_settings" },
    { "Power",          "screens.settings.power_settings" },
    { "Screen lock",    "screens.settings.lockscreen_settings" },
}

function QS.menu(inst)
    local items = {}
    for _, f in ipairs(FULL) do
        items[#items + 1] = {
            title = f[1],
            on_press = function()
                local scr = require("ezui.screen")
                -- The actions menu has already popped itself; the
                -- quick-settings sheet is on top now.
                local def = require(f[2])
                scr.pop()
                scr.push(scr.create(def, def.initial_state and def.initial_state() or {}))
            end,
        }
    end
    -- The global chords (Shift+Alt+...) are listed on the manual's key
    -- bindings page; this is the in-product way to find them.
    items[#items + 1] = {
        title = "Keyboard shortcuts",
        on_press = function()
            require("ezui.screen").pop()
            require("screens.tools.help").open_doc("Key bindings", "@manual/key-bindings.md")
        end,
    }
    return items
end

function QS:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then
        return "pop"
    end
    return nil
end

return QS
