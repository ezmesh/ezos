-- Settings -> Power.
--
-- Two manual overrides for the battery-aware power policy in
-- services.power:
--
--   * "Always Normal" pins the device to Normal regardless of battery
--     (useful when sat at a powered desk -- you don't care about
--     Frugal kicking in at 30%).
--   * "Force Survival now" pins the device to Survival regardless of
--     battery (useful when you need this to last another 4 hours).
--
-- The two are mutually exclusive; the service clears the other when
-- one flips on. A status line shows the current tier so the user can
-- tell whether the policy is doing anything.

local ui    = require("ezui")
local power = require("services.power")
local profiles = require("services.power_profiles")

local PowerSettings = { title = "Power" }

function PowerSettings.initial_state()
    return {
        always_normal = power.always_normal_on(),
        force_surv    = power.force_survival_on(),
        cpu_low       = power.cpu_idle_low_on(),
        light_sleep   = power.light_sleep_on(),
        auto_off      = power.auto_off_level(),
    }
end

local function tier_label()
    local mode = power.current_mode()
    if mode == "survival" then return "Survival" end
    if mode == "frugal"   then return "Low power" end
    return "Normal"
end

local function tier_description(mode)
    if mode == "survival" then
        return "Automatic adverts (if on) at a quarter of their rate. " ..
               "GPS clock sync and internet time stopped. App packets " ..
               "other than messages held back. Brightness capped at " ..
               "30 %. Radio TX power 17 dBm instead of 22."
    elseif mode == "frugal" then
        return "Automatic adverts (if on) at half their rate. GPS " ..
               "clock sync paused. Otherwise normal."
    end
    return "All radios and timers at their normal cadence."
end

function PowerSettings:build(state)
    local content = {}
    -- Profiles: each row applies a bundle of display / CPU / GPS prefs.
    -- The active one is derived from the current prefs, so a single
    -- setting changed elsewhere shows "Custom" rather than being undone.
    local active = profiles.current()
    content[#content + 1] = ui.section("Profile: " .. profiles.name(active))
    for _, p in ipairs(profiles.PROFILES) do
        content[#content + 1] = ui.list_item({
            title = p.name,
            subtitle = p.desc,
            radio = p.id == active,
            on_press = function()
                profiles.apply(p.id)
                self:set_state(PowerSettings.initial_state())
            end,
        })
    end
    if active == "custom" then
        content[#content + 1] = ui.setting_help("Custom: settings were changed after picking a profile. "
                .. "Pick one to reset them.")
    end
    content[#content + 1] = ui.list_item({
        title    = "Power off...",
        subtitle = "Turns everything off. Hold the trackball click to turn on.",
        icon     = "power",
        on_press = function() require("services.power_off").confirm() end,
    })
    content[#content + 1] = ui.section("Battery")
    content[#content + 1] = ui.list_item({
        title = "Battery log...",
        subtitle = require("services.battery_log").is_enabled() and "Logging" or "Off",
        on_press = function()
            local scr = require("ezui.screen")
            local def = require("screens.settings.battery_log")
            scr.push(scr.create(def, def.initial_state()))
        end,
    })
    local repeater = require("services.repeater")
    local modes = { "off", "charging", "always" }
    content[#content + 1] = ui.setting_row(ui.button("Repeater: " .. repeater.mode(), {
        on_press = function()
            local current = repeater.mode()
            local index = 1
            for i, mode in ipairs(modes) do if mode == current then index = i end end
            local result, err = repeater.set_mode(modes[index % #modes + 1])
            if not result then require("services.notifications").post({ title = err, source = "system" }) end
            self:set_state({})
        end,
    }))
    content[#content + 1] = ui.setting_help("Charging needs 3 min of stable voltage. Always uses battery.")


    content[#content + 1] = ui.setting_status("Current tier: " .. tier_label(), "ACCENT")
    content[#content + 1] = ui.setting_help(tier_description(power.current_mode()))

    -- ---- Always Normal ----
    content[#content + 1] = ui.setting_row(ui.toggle("Always Normal", state.always_normal, {
        on_change = function(v)
            power.set_always_normal(v)
            self:set_state({
                always_normal = v,
                -- `v and false or state.force_surv` would always
                -- return state.force_surv (Lua: v and false == false,
                -- false or x == x). Use `not v and state.force_surv`
                -- so flipping Always Normal on clears the visual
                -- state of the mutually-exclusive Force Survival.
                force_surv = not v and state.force_surv,
            })
        end,
    }), { gap = 6 })
    content[#content + 1] = ui.setting_help(
        "Pin to Normal even when battery drops. Useful when the " ..
        "device is on a powered desk and you don't want Low power " ..
        "to start backing off at 30 %.")

    -- ---- Force Survival ----
    content[#content + 1] = ui.setting_row(ui.toggle("Force Survival now", state.force_surv, {
        on_change = function(v)
            power.set_force_survival(v)
            self:set_state({
                force_surv = v,
                always_normal = not v and state.always_normal,
            })
        end,
    }), { gap = 4 })
    content[#content + 1] = ui.setting_help(
        "Stay in Survival whatever the battery level, to make it " ..
        "last a few more hours. GPS clock sync, internet time and " ..
        "app packets such as signal tests are paused; direct and " ..
        "channel messages still go out.")

    -- ---- CPU clock when idle ----
    content[#content + 1] = ui.setting_row(ui.toggle("Slow CPU when idle", state.cpu_low, {
        on_change = function(v)
            power.set_cpu_idle_low(v)
            self:set_state({ cpu_low = v })
        end,
    }), { gap = 4 })
    content[#content + 1] = ui.setting_help(
        "Run the processor slower while nothing is happening, and " ..
        "at full speed for input, drawing and games. On by default.")

    -- ---- WiFi idle power-off (services.wifi_power) ----
    local wp = require("services.wifi_power")
    content[#content + 1] = ui.list_item({
        title    = "Wi-Fi off when idle: " .. wp.label(wp.minutes()),
        subtitle = "Saves battery. Reconnects when an app needs it.",
        icon     = "wifi",
        on_press = function()
            local cur, nxt = wp.minutes(), wp.CHOICES[1]
            for i, v in ipairs(wp.CHOICES) do
                if v == cur then nxt = wp.CHOICES[i % #wp.CHOICES + 1] end
            end
            wp.set_minutes(nxt)
            self:set_state({})
        end,
    })

    -- ---- Light sleep while idle ----
    content[#content + 1] = ui.setting_row(ui.toggle("Light sleep when idle", state.light_sleep, {
        on_change = function(v)
            power.set_light_sleep(v)
            self:set_state({ light_sleep = v })
        end,
    }), { gap = 4 })
    content[#content + 1] = ui.setting_help(
        "On by default. The processor naps between tasks, also with the " ..
        "screen on, except while USB is connected to a computer, " ..
        "Wi-Fi or GPS is on, or sound plays. Messages still arrive.")

    -- Auto power off level (issue #375): Off or a percentage.
    local levels = power.auto_off_levels()
    local labels, sel = {}, 1
    for i, lv in ipairs(levels) do
        labels[i] = lv == 0 and "Auto power off: Off"
            or ("Auto power off at " .. lv .. "%")
        if lv == state.auto_off then sel = i end
    end
    content[#content + 1] = ui.setting_row(ui.dropdown(labels, {
        value = sel,
        on_change = function(idx)
            power.set_auto_off_level(levels[idx])
            self:set_state({ auto_off = levels[idx] })
        end,
    }), { gap = 4 })
    content[#content + 1] = ui.setting_help(
        "Off by default. Without a charger, a toast warns 2% above " ..
        "the level. After a minute at the level a 20 s countdown " ..
        "starts; any key cancels it for 5 minutes. Then the device " ..
        "saves everything and powers off instead of browning out.")

    content[#content + 1] = ui.setting_help(
        "Low power starts at 30 % battery and ends at 35 %. " ..
        "Survival starts at 10 % and ends at 15 %.")

    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("Power", { back = true }),
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, content)),
        ui.hint_bar({ { "enter", "select" }, { "back", "back" } }),
    })
end

function PowerSettings:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then return "pop" end
    return nil
end

return PowerSettings
