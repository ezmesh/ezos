local ui = require("ezui")
local clock = require("services.clock")
local dialog = require("ezui.dialog")
local Clock = { title = "Clock" }
function Clock.initial_state() return { tab = "Timers", error = "" } end
function Clock:result(ok, err) self:set_state({ error = ok and "" or err or "Could not save" }) end
function Clock:on_enter() self:set_state({}) end
function Clock:update()
    local second = ez.system.millis() // 1000
    if self._second ~= second then self._second = second; self:set_state({}) end
end
function Clock:build(state)
    local rows = {}
    local function item(title, subtitle, fn)
        rows[#rows + 1] = ui.list_item({ title = title, subtitle = subtitle, on_press = fn })
    end
    for _, tab in ipairs({ "Timers", "Stopwatch", "Alarms" }) do
        item((state.tab == tab and "> " or "") .. tab, nil,
            function() self:set_state({ tab = tab, error = "" }) end)
    end
    if state.error ~= "" then rows[#rows + 1] = ui.text_widget(state.error, { wrap = true, color = "RED" }) end
    if state.tab == "Timers" then
        item("New timer", "Duration in seconds (up to 24h)", function()
            dialog.prompt({ title = "Timer seconds", value = "60" }, function(value)
                self:result(clock.add_timer(tonumber(value)))
            end)
        end)
        for _, t in ipairs(clock.timers()) do
            item("Timer " .. t.id .. "  " .. clock.format(t.remaining), "Select to cancel", function()
                clock.cancel_timer(t.id); self:set_state({})
            end)
        end
    elseif state.tab == "Stopwatch" then
        local ms, running, laps = clock.stopwatch()
        rows[#rows + 1] = ui.text_widget(clock.format(ms), { color = "ACCENT" })
        item(running and "Pause" or "Start", nil, function() clock.start_stop(); self:set_state({}) end)
        item("Lap", "Cumulative elapsed time", function() self:result(clock.lap()) end)
        item("Reset", nil, function() clock.reset(); self:set_state({ error = "" }) end)
        for i = #laps, 1, -1 do
            rows[#rows + 1] = ui.text_widget("Lap " .. i .. "  " .. clock.format(laps[i]))
        end
    else
        if not ez.system.get_time() then
            rows[#rows + 1] = ui.text_widget("Set clock for alarms to ring", { wrap = true, color = "AMBER" })
        end
        item("New daily alarm", "Local time, HH:MM", function()
            dialog.prompt({ title = "Alarm HH:MM", value = "07:00" }, function(value)
                local h, m = value:match("^(%d%d):(%d%d)$")
                h, m = tonumber(h), tonumber(m)
                if not h or h > 23 or m > 59 then
                    self:result(nil, "Use HH:MM (00:00-23:59)")
                else self:result(clock.add_alarm(h * 60 + m)) end
            end)
        end)
        for i, a in ipairs(clock.alarms()) do
            item(clock.hhmm(a.minute) .. (a.enabled and "  On" or "  Off"), "Select to toggle", function()
                self:result(clock.toggle_alarm(i))
            end)
            item("Delete " .. clock.hhmm(a.minute), nil, function()
                dialog.confirm({ title = "Delete alarm?", message = clock.hhmm(a.minute), ok_label = "Delete" },
                    function() self:result(clock.remove_alarm(i)) end)
            end)
        end
    end
    rows[#rows + 1] = ui.toggle("Respect DND", clock.respect_dnd(), {
        on_change = function(v) self:result(clock.set_respect_dnd(v)) end,
    })
    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("Clock", { back = true }),
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 2 }, rows)),
        ui.hint_bar({ { "enter", "select" }, { "back", "back" } }),
    })
end
function Clock:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then return "pop" end
end
return Clock
