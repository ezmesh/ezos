-- Onboarding optional -- Wi-Fi (issue #398).
--
-- Offers the regular Settings -> Wi-Fi screen (scan, pick, password)
-- from inside the wizard. When a connection comes up while this step
-- is open, an update check is forced; the clock sync starts on its own
-- (services.ntp listens for wifi/connected). Skip leaves Wi-Fi as it is.

local ui = require("ezui")
local M  = require("screens.onboarding")

local PATH = "screens.onboarding.wifi"

local Wifi = { title = "Wi-Fi", no_restore = true }

local function status()
    local up = ez.wifi and ez.wifi.is_connected and ez.wifi.is_connected()
    local ssid = up and ez.wifi.get_ssid and ez.wifi.get_ssid() or nil
    return { connected = up and true or false, ssid = ssid }
end

function Wifi.initial_state()
    return status()
end

function Wifi:on_enter()
    self:set_state(status())
    if not self._sub then
        self._sub = ez.bus.subscribe("wifi/connected", function()
            local ok, upd = pcall(require, "services.update_check")
            if ok and upd.tick then upd.tick(true) end
            self:set_state(status())
        end)
    end
end

function Wifi:on_exit()
    if self._sub then ez.bus.unsubscribe(self._sub); self._sub = nil end
end

function Wifi:build(state)
    local line = state.connected
        and ("Connected to " .. M.ascii_only(state.ssid or "") .. ".")
        or "Not connected."
    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("Wi-Fi", { back = true, right = M.progress_label(PATH) }),
        ui.scroll({ grow = 1 },
            ui.padding({ 10, 12, 10, 12 },
                ui.vbox({ gap = 6 }, {
                    ui.text_widget("Optional: connect to Wi-Fi",
                        { color = "TEXT", font = "ark12", wrap = true }),
                    ui.text_widget(
                        "With Wi-Fi the clock sets itself and the device " ..
                        "checks for firmware updates. The mesh works " ..
                        "without it.",
                        { color = "TEXT_MUTED", font = "ark10", wrap = true }),
                    ui.text_widget(line,
                        { color = state.connected and "ACCENT" or "TEXT_MUTED",
                          font = "ark10", wrap = true }),
                    ui.padding({ 12, 0, 0, 0 },
                        ui.hbox({ gap = 8 }, {
                            ui.button(state.connected and "Continue" or "Choose network", {
                                on_press = function()
                                    if state.connected then
                                        M.advance(PATH)
                                    else
                                        local scr = require("ezui.screen")
                                        local def = require("screens.settings.wifi_settings")
                                        scr.push(scr.create(def, def.initial_state()))
                                    end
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

function Wifi:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then return "pop" end
    return M.horizontal_focus(key)
end

return Wifi
