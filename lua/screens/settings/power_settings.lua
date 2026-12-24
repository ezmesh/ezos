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
        return "Radio ADVERTs quartered. GPS sync and NTP stopped. " ..
               "Non-DM custom packets suppressed. Display brightness " ..
               "clamped. TX power one notch down."
    elseif mode == "frugal" then
        return "Radio ADVERTs halved. GPS sync paused. NTP cadence " ..
               "stretched. Otherwise normal."
    end
    return "All radios and timers at their normal cadence."
end

function PowerSettings:build(state)
    local content = {}
    -- Profiles: each row applies a bundle of display / CPU / GPS prefs.
    -- The active one is derived from the current prefs, so a single
    -- setting changed elsewhere shows "Custom" rather than being undone.
    local active = profiles.current()
    content[#content + 1] = ui.section_label("Profile: " .. profiles.name(active))
    for _, p in ipairs(profiles.PROFILES) do
        content[#content + 1] = ui.list_item({
            title = (p.id == active) and (p.name .. " (active)") or p.name,
            subtitle = p.desc,
            on_press = function()
                profiles.apply(p.id)
                self:set_state(PowerSettings.initial_state())
            end,
        })
    end
    if active == "custom" then
        content[#content + 1] = ui.padding({ 2, 8, 4, 8 },
            ui.text_widget("Custom: settings were changed after picking a profile. "
                .. "Pick one to reset them.",
                { wrap = true, color = "TEXT_MUTED", font = "ark12" }))
    end
    content[#content + 1] = ui.list_item({
        title    = "Power off...",
        subtitle = "Rail off + deep sleep. Hold trackball click to wake.",
        icon     = "power",
        on_press = function() require("services.power_off").confirm() end,
    })
    content[#content + 1] = ui.section_label("Battery")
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
    content[#content + 1] = ui.button("Repeater: " .. repeater.mode(), {
        on_press = function()
            local current = repeater.mode()
            local index = 1
            for i, mode in ipairs(modes) do if mode == current then index = i end end
            local result, err = repeater.set_mode(modes[index % #modes + 1])
            if not result then require("services.notifications").post({ title = err, source = "system" }) end
            self:set_state({})
        end,
    })
    content[#content + 1] = ui.padding({ 4, 8, 4, 8 },
        ui.text_widget("Charging needs 3 min of stable voltage. Always uses battery.", { wrap = true }))


    content[#content + 1] = ui.padding({ 8, 8, 2, 8 },
        ui.text_widget("Current tier: " .. tier_label(),
            { color = "ACCENT", font = "ark12" })
    )
    content[#content + 1] = ui.padding({ 0, 8, 8, 8 },
        ui.text_widget(tier_description(power.current_mode()),
            { wrap = true, color = "TEXT_MUTED", font = "ark12" })
    )

    -- ---- Always Normal ----
    content[#content + 1] = ui.padding({ 8, 8, 2, 8 },
        ui.toggle("Always Normal", state.always_normal, {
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
        })
    )
    content[#content + 1] = ui.padding({ 0, 8, 8, 8 },
        ui.text_widget(
            "Pin to Normal even when battery drops. Useful when the " ..
            "device is on a powered desk and you don't want Frugal " ..
            "to start backing off at 30 %.",
            { wrap = true, color = "TEXT_MUTED", font = "ark12" })
    )

    -- ---- Force Survival ----
    content[#content + 1] = ui.padding({ 6, 8, 2, 8 },
        ui.toggle("Force Survival now", state.force_surv, {
            on_change = function(v)
                power.set_force_survival(v)
                self:set_state({
                    force_surv = v,
                    always_normal = not v and state.always_normal,
                })
            end,
        })
    )
    content[#content + 1] = ui.padding({ 0, 8, 8, 8 },
        ui.text_widget(
            "Pin to Survival regardless of battery. Useful when you " ..
            "need the device to last another few hours and are OK " ..
            "with GPS / NTP / non-DM packets being suppressed.",
            { wrap = true, color = "TEXT_MUTED", font = "ark12" })
    )

    -- ---- CPU clock when idle ----
    content[#content + 1] = ui.padding({ 6, 8, 2, 8 },
        ui.toggle("Slow CPU when idle", state.cpu_low, {
            on_change = function(v)
                power.set_cpu_idle_low(v)
                self:set_state({ cpu_low = v })
            end,
        })
    )
    content[#content + 1] = ui.padding({ 0, 8, 8, 8 },
        ui.text_widget(
            "Run the CPU at 80 MHz while nothing is happening and at " ..
            "240 MHz for input, drawing and games. On by default.",
            { wrap = true, color = "TEXT_MUTED", font = "ark12" })
    )

    -- ---- WiFi idle power-off (services.wifi_power) ----
    local wp = require("services.wifi_power")
    content[#content + 1] = ui.list_item({
        title    = "WiFi off when idle: " .. wp.label(wp.minutes()),
        subtitle = "WiFi blocks light sleep. Reconnects when an app needs it.",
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
    content[#content + 1] = ui.padding({ 6, 8, 2, 8 },
        ui.toggle("Light sleep when idle", state.light_sleep, {
            on_change = function(v)
                power.set_light_sleep(v)
                self:set_state({ light_sleep = v })
            end,
        })
    )
    content[#content + 1] = ui.padding({ 0, 8, 8, 8 },
        ui.text_widget(
            "On by default. The CPU sleeps between tasks, also with the " ..
            "screen on. Not while USB is connected to a computer, WiFi " ..
            "or GPS is on, or sound plays. Keys are checked every 20 ms " ..
            "(50 ms with the screen off); messages still arrive.",
            { wrap = true, color = "TEXT_MUTED", font = "ark12" })
    )

    -- Auto power off level (issue #375): Off or a percentage.
    local levels = power.auto_off_levels()
    local labels, sel = {}, 1
    for i, lv in ipairs(levels) do
        labels[i] = lv == 0 and "Auto power off: Off"
            or ("Auto power off at " .. lv .. "%")
        if lv == state.auto_off then sel = i end
    end
    content[#content + 1] = ui.padding({ 6, 8, 2, 8 },
        ui.dropdown(labels, {
            value = sel,
            on_change = function(idx)
                power.set_auto_off_level(levels[idx])
                self:set_state({ auto_off = levels[idx] })
            end,
        })
    )
    content[#content + 1] = ui.padding({ 0, 8, 8, 8 },
        ui.text_widget(
            "Off by default. Without a charger, a toast warns 2% above " ..
            "the level. After a minute at the level a 20 s countdown " ..
            "starts; any key cancels it for 5 minutes. Then the device " ..
            "saves everything and powers off instead of browning out.",
            { wrap = true, color = "TEXT_MUTED", font = "ark12" })
    )

    content[#content + 1] = ui.padding({ 12, 8, 8, 8 },
        ui.text_widget(
            "Default thresholds: Frugal kicks in at <= 30 %, " ..
            "Survival at <= 10 %. Hysteresis: leave Frugal at >= 35 %, " ..
            "leave Survival at >= 15 %.",
            { wrap = true, color = "TEXT_MUTED", font = "ark12" })
    )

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
