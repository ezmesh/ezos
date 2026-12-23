-- Onboarding optional -- MeshCore phone app (issue #398).
--
-- "Use the phone app" switches Bluetooth on (services.ble_companion,
-- pref ble_on) and opens Settings -> Bluetooth, which shows the pairing
-- code while the phone pairs. Skip leaves Bluetooth as it is.

local ui = require("ezui")
local M  = require("screens.onboarding")

local PATH = "screens.onboarding.phone_app"

local Phone = { title = "Phone app", no_restore = true }

function Phone.initial_state()
    local ok, svc = pcall(require, "services.ble_companion")
    return { on = ok and svc.is_enabled() or false }
end

function Phone:on_enter()
    self:set_state(Phone.initial_state())
end

function Phone:build(state)
    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("Phone app", { back = true, right = M.progress_label(PATH) }),
        ui.scroll({ grow = 1 },
            ui.padding({ 10, 12, 10, 12 },
                ui.vbox({ gap = 6 }, {
                    ui.text_widget("Optional: use the MeshCore phone app?",
                        { color = "TEXT", font = "ark12", wrap = true }),
                    ui.text_widget(
                        "The MeshCore app on a phone can send and read " ..
                        "messages through this device over Bluetooth. " ..
                        "Pair it now, or later in Settings > Bluetooth.",
                        { color = "TEXT_MUTED", font = "ark10", wrap = true }),
                    ui.text_widget(state.on and "Bluetooth is on." or "Bluetooth is off.",
                        { color = state.on and "ACCENT" or "TEXT_MUTED",
                          font = "ark10", wrap = true }),
                    ui.padding({ 12, 0, 0, 0 },
                        ui.hbox({ gap = 8 }, {
                            ui.button(state.on and "Continue" or "Pair a phone", {
                                on_press = function()
                                    if state.on then M.advance(PATH); return end
                                    local ok, svc = pcall(require, "services.ble_companion")
                                    if ok then svc.set_enabled(true) end
                                    local scr = require("ezui.screen")
                                    local def = require("screens.settings.bluetooth")
                                    scr.push(scr.create(def, def.initial_state()))
                                end,
                            }),
                            ui.button("Skip", {
                                on_press = function() M.advance(PATH) end,
                            }),
                        })
                    ),
                })
            )
        ),
        ui.hint_bar({ { "enter", "select" }, { "back", "back" } }),
    })
end

function Phone:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then return "pop" end
    return M.horizontal_focus(key)
end

return Phone
