-- Meshtastic: listen to a Meshtastic mesh and exchange text with it.
--
-- The radio can only be on one mesh at a time, so this screen is also the
-- switch: "Start" retunes to the Meshtastic frequency slot and preset
-- (services.meshtastic / services.radio_params), "Stop" goes back to
-- MeshCore. Everything shown comes from services.meshtastic, which keeps
-- messages and nodes in RAM only.

local ui     = require("ezui")
local dialog = require("ezui.dialog")
local mt     = require("services.meshtastic")

local Screen = { title = "Meshtastic" }

local SHOWN_MESSAGES = 30
local SHOWN_NODES = 20

function Screen.initial_state()
    return { message = nil }
end

function Screen:on_enter()
    if self._sub then return end
    local me = self
    self._sub = ez.bus.subscribe("meshtastic/changed", function()
        me:set_state({})
    end)
end

function Screen:on_exit()
    if self._sub then ez.bus.unsubscribe(self._sub); self._sub = nil end
end

local function heading(text)
    return ui.padding({ 10, 8, 4, 8 }, ui.text_widget(text, { color = "ACCENT", font = "ark12" }))
end

local function note(text)
    return ui.padding({ 2, 8, 6, 8 },
        ui.text_widget(text, { wrap = true, color = "TEXT_MUTED", font = "ark12" }))
end

-- Routing errors a refused direct message can come back with.
local REFUSED = {
    [mt.ERR_NO_CHANNEL] = "needs public key",
    [mt.ERR_PKI_FAILED] = "key mismatch, try again",
    [mt.ERR_PKI_UNKNOWN_PUBKEY] = "node lacked our key, try again",
}

local function signal(item)
    local parts = {}
    if item.hops then parts[#parts + 1] = item.hops == 0 and "direct" or (item.hops .. " hops") end
    if item.rssi then parts[#parts + 1] = string.format("%d dBm", math.floor(item.rssi)) end
    return table.concat(parts, " | ")
end

function Screen:_compose(title, opts)
    dialog.prompt({ title = title, message = "Up to 200 characters", placeholder = "Message" },
        function(text)
            if not text or text == "" then return end
            local ok, err = mt.send_text(text, opts)
            self:set_state({ message = ok and "Sent" or ("Not sent: " .. tostring(err)) })
        end)
end

function Screen:_add_channel()
    dialog.prompt({ title = "Add channel", message = "name=key (base64, as the Meshtastic app shows it)",
                    password = true, placeholder = "friends=AQ==" }, function(text)
        local name, key = (text or ""):match("^%s*([^=]+)=(.*)$")
        if not name then
            self:set_state({ message = "Use name=key" })
            return
        end
        local ok, err = mt.add_channel(name, (key:gsub("%s", "")))
        self:set_state({ message = ok and ("Added " .. name) or err })
    end)
end

local function pick(title, names, current, on_pick)
    local idx = 1
    for i, n in ipairs(names) do if n == current then idx = i end end
    return ui.padding({ 2, 6, 2, 6 }, ui.dropdown(names, {
        value = idx,
        on_change = function(i) if names[i] then on_pick(names[i]) end end,
    }))
end

function Screen:build(state)
    local c = {}
    local active = mt.is_active()
    local radio = mt.radio_settings()
    local channels = mt.channels()

    if state.message then
        c[#c + 1] = ui.padding({ 6, 8, 2, 8 },
            ui.text_widget(state.message, { wrap = true, font = "ark12" }))
    end

    local where = radio
        and string.format("%.3f MHz, %s, slot %d of %d", radio.mhz, mt.preset(), radio.slot, radio.count)
        or "This preset does not fit the region"
    if active then
        c[#c + 1] = note("Listening on " .. where .. ". MeshCore is off until you stop.")
        c[#c + 1] = ui.list_item({ title = "Stop", subtitle = "Back to MeshCore",
            on_press = function()
                local ok = mt.stop()
                self:set_state({ message = ok and "Back on MeshCore" or "Could not switch back" })
            end })
        c[#c + 1] = ui.list_item({ title = "Send to " .. channels[1].label,
            subtitle = "Everyone on this channel can read it",
            on_press = function() self:_compose("To " .. channels[1].label, { channel = 1 }) end })
    else
        c[#c + 1] = note("Off. Starting moves the radio to " .. where ..
            "; MeshCore messages are not received or sent meanwhile.")
        c[#c + 1] = ui.list_item({ title = "Start", subtitle = "Listen to Meshtastic",
            on_press = function()
                local ok = mt.start()
                self:set_state({ message = ok and "Listening" or "Could not switch the radio" })
            end })
    end

    c[#c + 1] = heading("Messages")
    local messages = mt.messages()
    if #messages == 0 then
        c[#c + 1] = note(active and "Nothing received yet." or "No messages.")
    end
    for i = #messages, math.max(1, #messages - SHOWN_MESSAGES + 1), -1 do
        local m = messages[i]
        local sub = m.channel
        if m.dm then
            sub = m.pki and "Direct (PKI)"
                or (m.unverified and "Direct (channel key, sender unverified)" or "Direct (channel key)")
        end
        if m.status == "delivered" then
            sub = sub .. " | delivered"
        elseif m.status == "rejected" then
            local why = REFUSED[m.error]
            sub = sub .. " | refused" .. (why and (" (" .. why .. ")") or "")
        end
        local sig = signal(m)
        if sig ~= "" then sub = sub .. " | " .. sig end
        local item = { title = m.name .. ": " .. m.text, subtitle = sub }
        if active and not m.mine then
            item.on_press = function()
                self:_compose("To " .. m.name, { to = m.from, channel = 1 })
            end
        end
        c[#c + 1] = ui.list_item(item)
    end

    local nodes = mt.nodes()
    c[#c + 1] = heading("Nodes (" .. #nodes .. ")")
    for i = 1, math.min(#nodes, SHOWN_NODES) do
        local n = nodes[i]
        local sub = "!" .. n.id
        if n.key_mismatch then sub = sub .. " | KEY CHANGED" end
        local sig = signal(n)
        if sig ~= "" then sub = sub .. " | " .. sig end
        if n.lat and n.lon then sub = sub .. string.format(" | %.4f, %.4f", n.lat, n.lon) end
        local item = { title = n.name, subtitle = sub }
        if active then
            item.on_press = function()
                self:_compose("To " .. n.name, { to = n.id, channel = 1 })
            end
        end
        c[#c + 1] = ui.list_item(item)
    end

    c[#c + 1] = heading("Channels")
    for i, ch in ipairs(channels) do
        local info = ez.meshtastic.channel_info({ name = ch.name, psk = ch.psk })
        local kind = not info and "invalid" or info.key_len == 0 and "not encrypted"
            or info.public and "default key (public)" or "private key"
        local item = { title = ch.label, subtitle = (i == 1 and "Primary | " or "") .. kind }
        if i > 1 then
            item.on_press = function()
                dialog.confirm({ title = "Remove channel?", message = ch.label, ok_label = "Remove" },
                    function() mt.remove_channel(i) end)
            end
        end
        c[#c + 1] = ui.list_item(item)
    end
    c[#c + 1] = ui.list_item({ title = "Add channel...", on_press = function() self:_add_channel() end })

    c[#c + 1] = heading("Region and preset")
    local regions, presets = {}, {}
    for _, r in ipairs(ez.meshtastic.regions()) do regions[#regions + 1] = r.name end
    for _, p in ipairs(ez.meshtastic.presets()) do presets[#presets + 1] = p.name end
    c[#c + 1] = pick("Region", regions, mt.region(), function(name)
        self:set_state({ message = not mt.configure(name, nil)
            and (mt.preset() .. " does not fit " .. name) or nil })
    end)
    c[#c + 1] = pick("Preset", presets, mt.preset(), function(name)
        self:set_state({ message = not mt.configure(nil, name)
            and (name .. " does not fit " .. mt.region()) or nil })
    end)

    local st = mt.stats()
    c[#c + 1] = note(string.format(
        "Frames %d, decoded %d, duplicates %d, not readable %d, sent %d. " ..
        "A direct message is readable once the sender's node info (its key) was heard.",
        st.frames, st.decoded, st.duplicates, st.undecoded, st.sent))
    c[#c + 1] = ui.list_item({ title = "Clear", subtitle = "Forget messages, nodes and saved keys",
        on_press = function() mt.clear({ saved = true }); self:set_state({ message = nil }) end })

    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("Meshtastic", { back = true }),
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, c)),
        ui.hint_bar({ { "enter", "select" }, { "back", "back" } }),
    })
end

function Screen:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then return "pop" end
    return nil
end

return Screen
