-- Settings -> Power -> Battery log: start/stop services.battery_log, set
-- the run label written into each log header, and open saved logs in the
-- graph screen.

local ui     = require("ezui")
local dialog = require("ezui.dialog")
local blog   = require("services.battery_log")

local S = { title = "Battery log", update_ms = 1000 }

function S.initial_state() return {} end

function S:update()
    -- Refresh the sample counter once a minute-ish without a timer of our own.
    local t = ez.system.millis() // 5000
    if self._tick ~= t then self._tick = t; self:set_state({}) end
end

function S:build(state)
    local st = blog.status()
    local rows = {}
    rows[#rows + 1] = ui.padding({ 6, 8, 2, 8 }, ui.toggle("Log battery every minute", blog.is_enabled(), {
        on_change = function(v) blog.set_enabled(v); self:set_state({}) end,
    }))
    local status
    if st.running then
        status = (st.error and ("Error: " .. st.error) or "Logging") ..
            " | " .. st.rows .. " rows" ..
            (st.path and (" | " .. st.path:match("[^/]+$")) or "")
    else
        status = "Stopped. Writes to /sd/batlog/, one file per run."
    end
    rows[#rows + 1] = ui.padding({ 0, 8, 6, 8 },
        ui.text_widget(status, { wrap = true, color = "TEXT_MUTED", font = "ark12" }))
    rows[#rows + 1] = ui.list_item({
        title = "Label: " .. (blog.label() ~= "" and blog.label() or "(none)"),
        on_press = function()
            dialog.prompt({ title = "Run label (32 chars)", value = blog.label() }, function(v)
                blog.set_label(v or "")
                self:set_state({})
            end)
        end,
    })
    rows[#rows + 1] = ui.text_widget("Logs", { color = "ACCENT" })
    local logs = blog.list()
    if #logs == 0 then
        rows[#rows + 1] = ui.padding({ 2, 8, 2, 8 },
            ui.text_widget("No logs on the SD card yet.", { color = "TEXT_MUTED" }))
    end
    for _, l in ipairs(logs) do
        rows[#rows + 1] = ui.list_item({
            title = l.name,
            subtitle = string.format("%d KB", (l.size + 1023) // 1024),
            on_press = function()
                local scr = require("ezui.screen")
                local def = require("screens.settings.battery_graph")
                scr.push(scr.create(def, def.initial_state(l.path)))
            end,
        })
    end
    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("Battery log", { back = true }),
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, rows)),
        ui.hint_bar({ { "enter", "select" }, { "back", "back" } }),
    })
end

function S:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then return "pop" end
    return nil
end

return S
