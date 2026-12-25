-- Emoji picker: a grid of every emoji the display can draw, in Unicode
-- (CLDR) order and grouped in tabs (ez.display.emoji_groups). The first
-- tab, "React", is the reaction palette (services.reactions), so the
-- quick set matches what the reaction sheet offers.
--
-- Opened from the chat composer's Alt+M menu ("Insert emoji"). Trackball
-- or arrow keys move the selection; UP from the top row moves to the tab
-- row, where LEFT/RIGHT switch tabs and DOWN returns to the grid. Enter
-- picks: the screen pops first, then calls `on_pick(emoji_utf8)`.
-- Back closes without picking.

local ui        = require("ezui")
local node_mod  = require("ezui.node")
local theme     = require("ezui.theme")
local dl        = require("ezui.dl")
local screen_mod = require("ezui.screen")

local Picker = { title = "Emoji" }

local SCALE = 2       -- glyphs drawn at 2x: 24 px (normal) / 32 px (Large text)
local GAP = 4         -- pixels between cells
local TAB_PAD = 6

-- Columns of the last drawn grid; UP/DOWN step by this many cells.
local last_cols = 8

local function groups()
    local out = { { name = "React", emoji = {} } }
    local palette = require("services.reactions").EMOJI_PALETTE
    for i = 1, #palette do out[1].emoji[i] = palette[i] end
    local ok, list = pcall(function() return ez.display.emoji_groups() end)
    if ok and type(list) == "table" then
        for _, g in ipairs(list) do
            if #g.emoji > 0 then out[#out + 1] = g end
        end
    end
    return out
end

function Picker.initial_state(opts)
    opts = opts or {}
    return {
        on_pick = opts.on_pick,
        groups = groups(),
        tab = 1,
        sel = 1,
        on_tabs = false,
        top_row = 0,
    }
end

-- Grid geometry for the current font. Returns cell, cols, rows-visible.
local function geometry(w, h)
    dl.font("body")
    ez.display.set_emoji_scale(SCALE)
    local glyph = ez.display.get_emoji_size()
    ez.display.set_emoji_scale(1)
    local cell = glyph + GAP
    local cols = math.max(1, math.floor(w / cell))
    local rows = math.max(1, math.floor(h / cell))
    return cell, cols, rows, glyph
end

if not node_mod.handler("emoji_grid") then
    node_mod.register("emoji_grid", {
        measure = function(n, max_w, max_h)
            return max_w, max_h
        end,

        draw = function(n, d, x, y, w, h)
            local st = n.state
            local group = st.groups[st.tab]

            -- Tab row: the active tab in the accent box, the focused one ringed.
            dl.font("sec")
            local th = theme.font_height() + 4
            x, w = x + 4, w - 8
            local tx = x
            local first = math.max(1, st.tab - 2)
            for i = first, #st.groups do
                local label = st.groups[i].name
                local tw = theme.text_width(label) + TAB_PAD * 2
                if tx + tw > x + w then break end
                if i == st.tab then
                    if st.on_tabs then
                        dl.focus_box(d, tx, y, tw, th, 2)
                        d.draw_text(tx + TAB_PAD, y + 2, label, dl.c("ACCENT"))
                    else
                        dl.box(d, tx, y, tw, th, 2, dl.c("ACCENT"))
                        d.draw_text(tx + TAB_PAD, y + 2, label, dl.c("ACCENT_INK"))
                    end
                else
                    d.draw_text(tx + TAB_PAD, y + 2, label, dl.c("MUTED"))
                end
                tx = tx + tw + 2
            end

            local gy = y + th + 4
            local cell, cols, rows, glyph = geometry(w, h - (gy - y))
            last_cols = cols
            local sel_row = math.floor((st.sel - 1) / cols)
            if sel_row < st.top_row then st.top_row = sel_row end
            if sel_row >= st.top_row + rows then st.top_row = sel_row - rows + 1 end

            local ox = x + math.floor((w - cols * cell) / 2) + GAP // 2
            dl.font("body")
            ez.display.set_emoji_scale(SCALE)
            local ink = dl.c("TEXT")
            for r = 0, rows - 1 do
                for c = 0, cols - 1 do
                    local i = (st.top_row + r) * cols + c + 1
                    local e = group.emoji[i]
                    if not e then break end
                    local cx, cy = ox + c * cell, gy + r * cell
                    if i == st.sel and not st.on_tabs then
                        dl.focus_box(d, cx - GAP // 2, cy - GAP // 2, cell, cell, 2)
                    end
                    d.draw_text(cx, cy, e, ink)
                end
            end
            ez.display.set_emoji_scale(1)
        end,
    })
end

function Picker:build(state)
    return ui.vbox({ gap = 0, bg = "INK" }, {
        { type = "emoji_grid", state = state, grow = 1 },
        ui.hint_bar({ { "enter", "insert" }, { "back", "cancel" } }),
    })
end

function Picker:handle_key(key)
    local st = self._state
    local s = key.special
    if s == "BACKSPACE" or s == "ESCAPE" then return "pop" end
    local count = #st.groups[st.tab].emoji
    local cols = last_cols

    if st.on_tabs then
        if s == "LEFT" and st.tab > 1 then
            self:set_state({ tab = st.tab - 1, sel = 1, top_row = 0 })
        elseif s == "RIGHT" and st.tab < #st.groups then
            self:set_state({ tab = st.tab + 1, sel = 1, top_row = 0 })
        elseif s == "DOWN" or s == "ENTER" then
            self:set_state({ on_tabs = false })
        end
        return "handled"
    end

    local sel = st.sel
    if s == "LEFT" then sel = math.max(1, sel - 1)
    elseif s == "RIGHT" then sel = math.min(count, sel + 1)
    elseif s == "DOWN" then sel = math.min(count, sel + cols)
    elseif s == "UP" then
        if sel <= cols then
            self:set_state({ on_tabs = true })
            return "handled"
        end
        sel = sel - cols
    elseif s == "ENTER" then
        local e = st.groups[st.tab].emoji[sel]
        local cb = st.on_pick
        screen_mod.pop()
        if e and cb then cb(e) end
        return "handled"
    else
        return nil
    end
    if sel ~= st.sel then self:set_state({ sel = sel }) end
    return "handled"
end

return Picker
