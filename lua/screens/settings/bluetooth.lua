-- Settings -> Bluetooth (issue #258): the BLE link for the MeshCore phone
-- apps. On/off (pref ble_on, default off), link state, the pairing code
-- while a phone pairs, and the paired phones with Forget. The transport
-- is ez.ble; services/ble_companion speaks the protocol.

local ui     = require("ezui")
local dialog = require("ezui.dialog")
local svc    = require("services.ble_companion")

local Bluetooth = { title = "Bluetooth" }

local STATE_LABEL = {
    off = "Off",
    idle = "Starting",
    advertising = "Waiting for a phone",
    connected = "Phone connected, not paired yet",
    secured = "Phone connected",
}

local function snapshot()
    local st = ez.ble.status()
    return {
        on = svc.is_enabled(),
        status = st,
        bonds = ez.ble.bonds(),
        queued = svc.queued(),
        need_restart = svc.is_enabled() and not st.enabled and not ez.ble.available(),
    }
end

function Bluetooth.initial_state()
    return snapshot()
end

function Bluetooth:_refresh(extra)
    if not self._alive then return end
    local s = snapshot()
    for k, v in pairs(extra or {}) do s[k] = v end
    self:set_state(s)
end

function Bluetooth:on_enter()
    self._alive = true
    if not self._subs then
        local cb = function() self:_refresh() end
        self._subs = {
            ez.bus.subscribe("ble/state", cb),
            ez.bus.subscribe("ble/passkey", cb),
            ez.bus.subscribe("ble/pair_failed", function()
                self:_refresh({ message = "Pairing failed. Try again from the phone." })
            end),
        }
    end
    self:_refresh()
end

function Bluetooth:on_leave()
    self._alive = false
end

function Bluetooth:on_exit()
    self._alive = false
    for _, id in ipairs(self._subs or {}) do ez.bus.unsubscribe(id) end
    self._subs = nil
end

local function heading(text)
    return ui.padding({ 10, 8, 4, 8 }, ui.text_widget(text, { color = "ACCENT", font = "ark12" }))
end

local function note(text, color)
    return ui.padding({ 2, 8, 6, 8 },
        ui.text_widget(text, { wrap = true, color = color or "TEXT_MUTED", font = "ark12" }))
end

function Bluetooth:build(state)
    local st = state.status
    local c = {}

    c[#c + 1] = ui.padding({ 4, 6, 2, 6 },
        ui.toggle("Bluetooth (MeshCore app)", state.on, {
            on_change = function(val)
                local ok, err = svc.set_enabled(val)
                local msg = nil
                if not ok and err == "restart" then
                    msg = "Restart to turn Bluetooth on."
                elseif not ok and err == "memory" then
                    msg = "Not enough memory. Restart, or turn WiFi off, and try again."
                elseif not ok then
                    msg = "Not started: " .. tostring(err)
                end
                self:_refresh({ message = msg })
            end,
        }))

    if state.need_restart then
        c[#c + 1] = note("Bluetooth memory is only reserved at boot. Restart to turn it on.")
        c[#c + 1] = ui.list_item({ title = "Restart now", on_press = function()
            ez.system.restart()
        end })
    else
        c[#c + 1] = note(STATE_LABEL[st.state] or st.state)
    end
    if state.message then c[#c + 1] = note(state.message, "AMBER") end

    if st.enabled and st.passkey and st.state ~= "secured" then
        c[#c + 1] = heading("Pairing code")
        c[#c + 1] = ui.padding({ 2, 8, 6, 8 },
            ui.text_widget(st.passkey, { color = "TEXT", font = "ark16" }))
        c[#c + 1] = note("In the MeshCore app, connect to \"MeshCore-"
            .. (ez.mesh.get_node_name() or "") .. "\" and enter this code. "
            .. "It changes every time Bluetooth is turned on.")
    end
    if st.state == "secured" then
        c[#c + 1] = note("Messages waiting for the app: " .. state.queued)
        c[#c + 1] = ui.list_item({ title = "Disconnect", on_press = function()
            ez.ble.disconnect()
        end })
    end

    c[#c + 1] = heading("Paired phones")
    if not st.enabled then
        c[#c + 1] = note("Turn Bluetooth on to see paired phones.")
    elseif #state.bonds == 0 then
        c[#c + 1] = note("None")
    end
    for _, addr in ipairs(state.bonds) do
        c[#c + 1] = ui.list_item({ title = addr, subtitle = "Press to forget",
            on_press = function()
                dialog.confirm({ title = "Forget phone?",
                                 message = addr .. " must pair again with a new code.",
                                 ok_label = "Forget" }, function()
                    ez.ble.forget(addr)
                    self:_refresh({ message = "Forgot " .. addr })
                end)
            end })
    end

    c[#c + 1] = note("The app sees your contacts, channels and messages. Messages "
        .. "sent from the app show up in the same conversations here. "
        .. "Bluetooth uses extra battery and keeps the device out of light "
        .. "sleep while on.")

    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("Bluetooth", { back = true }),
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, c)),
        ui.hint_bar({ { "enter", "select" }, { "back", "back" } }),
    })
end

function Bluetooth:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then
        return "pop"
    end
    return nil
end

return Bluetooth
