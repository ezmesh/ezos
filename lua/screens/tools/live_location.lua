local ui = require("ezui")
local dialog = require("ezui.dialog")
local live = require("services.live_location")
local Screen = { title = "Live location" }
function Screen.initial_state()
    return { selected = {}, interval = 300, duration = 3600, distance = 25, error = "" }
end
function Screen:update()
    local second = ez.system.millis() // 1000
    if self._second ~= second then self._second = second; self:set_state({}) end
end
function Screen:build(state)
    local rows, status = {}, live.status()
    local function item(title, subtitle, fn)
        rows[#rows+1] = ui.list_item({ title = title, subtitle = subtitle, on_press = fn })
    end
    rows[#rows+1] = ui.paragraph(status.active and "Sharing is on" or "Sharing is off",
        { color = status.active and "ACCENT" or "MUTED", wrap = false })
    if state.error ~= "" then rows[#rows+1] = ui.paragraph(state.error, { color = "RED" }) end
    if status.active then
        rows[#rows+1] = ui.paragraph(status.text .. " | " .. math.ceil(status.remaining/60) .. " min left")
        item("Stop sharing", "Stop now; in-flight packets may arrive", function() live.stop(); self:set_state({}) end)
    else
        item("Start sharing", "Confirm selected recipients first", function()
            local names, keys = {}, {}
            for _, c in ipairs(require("services.contacts").get_all()) do
                if state.selected[c.pub_key_hex] then keys[#keys+1] = c.pub_key_hex; names[#names+1] = c.name end
            end
            local target = state.channel or table.concat(names, ", ")
            if target == "" then self:set_state({ error = "Choose contacts or a private channel" }); return end
            dialog.confirm({ title = "Share live GPS?", message = target:gsub("[^ -~]", "?") .. " for " .. state.duration // 60 .. " min", ok_label = "Share" }, function()
                local ok, err = live.start({ contacts = keys, channel = state.channel,
                    interval = state.interval, duration = state.duration, distance = state.distance })
                self:set_state({ error = ok and "" or err })
            end)
        end)
        -- One-of-N settings are dropdowns whose option labels name the
        -- setting, like the other settings screens.
        local function choice(field, values, fmt)
            local labels, cur = {}, 1
            for i, v in ipairs(values) do
                labels[i] = fmt(v)
                if v == state[field] then cur = i end
            end
            rows[#rows+1] = ui.padding({ 2, 6, 2, 6 }, ui.dropdown(labels, { value = cur,
                on_change = function(idx) self:set_state({ [field] = values[idx] }) end }))
        end
        choice("interval", { 60, 300, 900 }, function(v) return "Send every " .. v // 60 .. " min" end)
        choice("duration", { 900, 3600, 14400 }, function(v) return "Share for " .. v // 60 .. " min" end)
        choice("distance", { 0, 25, 100, 500 }, function(v)
            return v == 0 and "Send even when still" or ("Only after moving " .. v .. " m") end)
        local all = require("services.contacts").get_all()
        if #all > 0 then rows[#rows+1] = ui.section_label("Contacts (up to 8)") end
        for _, c in ipairs(all) do
            rows[#rows+1] = ui.toggle((c.name:gsub("[^ -~]", "?")), state.selected[c.pub_key_hex] == true, { on_change = function(v)
                state.selected[c.pub_key_hex] = v or nil
                state.channel = nil; self:set_state({})
            end })
        end
        local private = {}
        for _, ch in ipairs(require("services.channels").get_list()) do
            if not ch.is_public then private[#private+1] = ch end
        end
        if #private > 0 then rows[#rows+1] = ui.section_label("Or a private channel") end
        for _, ch in ipairs(private) do
            rows[#rows+1] = ui.toggle((ch.name:gsub("[^ -~]", "?")), state.channel == ch.name, { on_change = function(v)
                state.channel = v and ch.name or nil
                self:set_state({ selected = {} })
            end })
        end
    end
    rows[#rows+1] = ui.toggle("Accept incoming pins", live.accept_incoming(), { on_change = function(value)
        local ok = live.set_accept_incoming(value)
        self:set_state({ error = ok and "" or "Could not save privacy setting" })
    end })
    rows[#rows+1] = ui.paragraph("Incoming never starts sharing. Survival pauses unless SOS is active. Private-channel pins identify a group member, not a verified person.", { color = "MUTED" })
    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("Live location", { back = true }),
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 2 }, rows)),
        ui.hint_bar({ { "enter", "select" }, { "back", "back" } }),
    })
end
function Screen:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then return "pop" end
end
return Screen
