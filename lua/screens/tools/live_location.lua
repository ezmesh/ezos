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
    rows[#rows+1] = ui.text_widget(status.active and "Sharing ON" or "Sharing OFF", { color = status.active and "AMBER" or "TEXT" })
    if state.error ~= "" then rows[#rows+1] = ui.text_widget(state.error, { color = "RED", wrap = true }) end
    if status.active then
        rows[#rows+1] = ui.text_widget(status.text .. " | " .. math.ceil(status.remaining/60) .. " min left", { wrap = true })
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
        item("Send every " .. state.interval // 60 .. " min", "Select to cycle 1 / 5 / 15", function()
            self:set_state({ interval = ({[60]=300, [300]=900, [900]=60})[state.interval] })
        end)
        item("Stop after " .. state.duration // 60 .. " min", "Select to cycle 15 / 60 / 240", function()
            self:set_state({ duration = ({[900]=3600, [3600]=14400, [14400]=900})[state.duration] })
        end)
        item(state.distance == 0 and "Send even when not moving" or ("Only when moved " .. state.distance .. " m"), "Select to cycle 0 / 25 / 100 / 500", function()
            self:set_state({ distance = ({[0]=25, [25]=100, [100]=500, [500]=0})[state.distance] })
        end)
        for _, c in ipairs(require("services.contacts").get_all()) do
            item((state.selected[c.pub_key_hex] and "[x] " or "[ ] ") .. c.name:gsub("[^ -~]", "?"), "DM recipient (up to 8)", function()
                state.selected[c.pub_key_hex] = not state.selected[c.pub_key_hex]
                state.channel = nil; self:set_state({})
            end)
        end
        for _, ch in ipairs(require("services.channels").get_list()) do
            if not ch.is_public then
                item((state.channel == ch.name and "[x] " or "[ ] ") .. ch.name:gsub("[^ -~]", "?"), "Private channel; replaces contact selection", function()
                    state.channel = state.channel ~= ch.name and ch.name or nil
                    self:set_state({ selected = {} })
                end)
            end
        end
    end
    rows[#rows+1] = ui.toggle("Accept incoming pins", live.accept_incoming(), { on_change = function(value)
        local ok = live.set_accept_incoming(value)
        self:set_state({ error = ok and "" or "Could not save privacy setting" })
    end })
    rows[#rows+1] = ui.text_widget("Incoming never starts sharing. Survival pauses unless SOS is active. Private-channel pins identify a group member, not a verified person.", { wrap = true, color = "MUTED" })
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
