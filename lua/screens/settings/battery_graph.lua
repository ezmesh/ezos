-- Battery log graph: plots one /sd/batlog CSV (services.battery_log).
-- Battery % is drawn in the accent colour on a 0-100 scale, voltage in
-- amber on a fixed 3.0-4.4 V scale (USB charging reads up to ~4.4 V), against hours since the first row.
-- By default the run starts at the unplug moment (first row after the last
-- one on USB, services.battery_log.unplug_index), so time on USB before the
-- test began is not drawn; Enter toggles showing the whole log.
-- Left/Right step through the other logs in the folder.

local ui    = require("ezui")
local node  = require("ezui.node")
local theme = require("ezui.theme")
local blog  = require("services.battery_log")

local MV_LO, MV_HI = 3000, 4400

local function summary(rows)
    if #rows < 2 then return "Not enough samples yet" end
    local a, b = rows[1], rows[#rows]
    local h = (b.up - a.up) / 3600
    local s = string.format("%.1f h  %s%% -> %s%%", h, tostring(a.pct), tostring(b.pct))
    if h > 0 and a.pct and b.pct then
        s = s .. string.format("  %.1f %%/h", (a.pct - b.pct) / h)
    end
    return s
end

if not node.handler("batlog_graph") then
    node.register("batlog_graph", {
        focusable = false,
        measure = function(n, max_w, max_h) return max_w, max_h end,
        draw = function(n, d, x, y, w, h)
            d.fill_rect(x, y, w, h, theme.color("BG"))
            theme.set_font("ark10")
            local fh = theme.font_height()
            local log = n.log
            local all = log and log.rows or {}
            local rows, note = all, "whole log"
            if not n.show_all then
                local i = blog.unplug_index(all)
                if i == nil then
                    rows, note = {}, "still on USB"
                else
                    rows, note = {}, (i > 1 and "from unplug" or "whole log")
                    for k = i, #all do rows[#rows + 1] = all[k] end
                end
            end
            local info = log and log.info or {}
            local title = (info.label ~= nil and info.label ~= "" and info.label or "(no label)")
                .. "  " .. (info.sha or "?")
            d.draw_text(x + 4, y + 2, title, theme.color("TEXT"))
            d.draw_text(x + 4, y + 2 + fh, note .. "  " .. summary(rows), theme.color("MUTED"))

            local gx, gy = x + 26, y + 2 * fh + 8
            local gw, gh = w - 26 - 30, h - (gy - y) - fh - 6
            if gw < 20 or gh < 20 then return end
            local line = theme.color("LINE")
            d.fill_rect(gx, gy, 1, gh, line)
            d.fill_rect(gx, gy + gh, gw, 1, line)
            for i = 0, 4 do
                local yy = gy + gh - (gh * i) // 4
                d.fill_rect(gx + 1, yy, gw, 1, theme.color("S2"))
                d.draw_text(x + 2, yy - fh // 2, tostring(i * 25), theme.color("ACCENT"))
            end
            d.draw_text(gx + gw + 3, gy - fh // 2, string.format("%.1fV", MV_HI / 1000), theme.color("AMBER"))
            d.draw_text(gx + gw + 3, gy + gh - fh // 2, string.format("%.1fV", MV_LO / 1000), theme.color("AMBER"))
            if #rows < 1 then return end
            local t0 = rows[1].up
            local span = math.max(rows[#rows].up - t0, 60)
            d.draw_text(gx, gy + gh + 3, "0 h", theme.color("MUTED"))
            local endl = string.format("%.1f h", span / 3600)
            d.draw_text(gx + gw - theme.text_width(endl), gy + gh + 3, endl, theme.color("MUTED"))

            local function px(r) return gx + 1 + ((r.up - t0) * (gw - 2)) // span end
            local function plot(field, lo, hi, color)
                local lx, ly
                for _, r in ipairs(rows) do
                    local v = r[field]
                    if v then
                        v = math.max(lo, math.min(hi, v))
                        local cx = px(r)
                        local cy = gy + gh - math.floor((v - lo) * gh / (hi - lo))
                        if lx then d.draw_line(lx, ly, cx, cy, color)
                        else d.fill_rect(cx, cy, 1, 1, color) end
                        lx, ly = cx, cy
                    end
                end
            end
            plot("mv", MV_LO, MV_HI, theme.color("AMBER"))
            plot("pct", 0, 100, theme.color("ACCENT"))
        end,
    })
end

local Graph = { title = "Battery graph" }

function Graph.initial_state(path)
    return { path = path }
end

function Graph:load(path)
    local log = blog.read(path)
    self._graph = { type = "batlog_graph", grow = 1, log = log,
                    show_all = self._show_all }
    self:set_state({ path = path, err = log == nil })
end

function Graph:on_enter()
    if self._graph then return end
    -- Opened without a log (e.g. pushed directly): show the newest one,
    -- or an empty state when there are none.
    local path = self._state.path
    if not path then
        local logs = blog.list()
        path = logs[1] and logs[1].path
    end
    if not path then self:set_state({ none = true }); return end
    self:load(path)
end

function Graph:build(state)
    if state.none then
        return ui.vbox({ gap = 0, bg = "BG" }, {
            ui.title_bar("Battery graph", { back = true }),
            ui.empty_state({ icon = "power", title = "No battery logs",
                body = "Start one in Settings > Power > Battery log.", grow = 1 }),
            ui.hint_bar({ { "back", "back" } }),
        })
    end
    local name = (state.path or ""):match("[^/]+$") or "?"
    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("Battery graph", { back = true, right = name }),
        self._graph or ui.text_widget("Loading..."),
        ui.hint_bar({ { "enter", "USB part" }, { "left/right", "log" }, { "back", "back" } }),
    })
end

function Graph:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then return "pop" end
    if key.special == "ENTER" then
        self._show_all = not self._show_all
        if self._graph then self._graph.show_all = self._show_all end
        self:set_state({})
        return "handled"
    end
    if key.special == "LEFT" or key.special == "RIGHT" then
        local logs = blog.list()
        for i, l in ipairs(logs) do
            if l.path == self._state.path then
                -- list() is newest first, so Right moves to an older log.
                local j = i + (key.special == "RIGHT" and 1 or -1)
                if logs[j] then self:load(logs[j].path) end
                return "handled"
            end
        end
    end
    return nil
end

return Graph
