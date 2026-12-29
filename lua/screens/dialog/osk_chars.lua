-- Character picker for the on-screen action palette (issue #215).
--
-- A grid of letters, digits and symbols. Selecting a cell queues that
-- character as a key press for the screen underneath and re-opens the
-- picker, so a word can be typed without the physical letter keys. Move
-- with the trackball or navigation keys, or tap a cell. The top row
-- switches between the character pages.

local ui     = require("ezui")
local theme  = require("ezui.theme")
local node   = require("ezui.node")
local sheet  = require("screens.dialog.sheet")

local Chars = { title = "Characters", fullscreen = true, back_hint = false, text_entry = true,
                   restore_caller_focus = true }

local PAGES = {
    { name = "abc",  chars = "abcdefghijklmnopqrstuvwxyz" },
    { name = "ABC",  chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZ" },
    { name = "123",  chars = "0123456789" },
    { name = "#+=",  chars = ".,:;!?'\"-_/\\()[]{}<>@#$%^&*+=|~`" },
}
local COLS = 9
-- 28 px rows keep each cell near the 32 px touch target floor while the
-- tallest page (four rows plus the tabs) still fits the sheet at 240 px.
local CELL_H = 28

-- Remembered between re-opens so typing a word keeps the page and cell.
local memory = { page = 1, row = 1, col = 1 }

local function cell_count(page) return #PAGES[page].chars end
local function grid_rows(page) return math.ceil(cell_count(page) / COLS) end

-- Send the chosen character and re-open the picker afterwards.
local function pick(ch)
    local screen = require("ezui.screen")
    screen.pop()
    screen.inject_key({ character = ch }, function() Chars.open() end)
end

if not node.handler("osk_keys") then
    node.register("osk_keys", {
        focusable = true,

        measure = function(n, max_w, max_h)
            return max_w, CELL_H * (1 + grid_rows(memory.page))
        end,

        draw = function(n, d, x, y, w, h)
            local dl = require("ezui.dl")
            theme.set_font("ark12")
            n._geom = { x = x, y = y, w = w }
            local tab_w = w // #PAGES
            -- Row 0: page tabs.
            for i, p in ipairs(PAGES) do
                local sel = (memory.row == 0 and memory.col == i)
                local tx = x + (i - 1) * tab_w
                if sel then dl.focus_box(d, tx, y, tab_w - 2, CELL_H - 2, 2)
                elseif i == memory.page then
                    dl.ring(d, tx, y, tab_w - 2, CELL_H - 2, 2, dl.c("ACCENT"), dl.c("S1"), 1)
                else
                    dl.ring(d, tx, y, tab_w - 2, CELL_H - 2, 2, dl.c("LINE"), dl.c("S1"), 1)
                end
                local tw = theme.text_width(p.name)
                d.draw_text(tx + (tab_w - 2 - tw) // 2,
                    y + (CELL_H - 2 - theme.font_height()) // 2, p.name, dl.c("TEXT"))
            end
            -- Character cells.
            local cw = w // COLS
            local chars = PAGES[memory.page].chars
            for i = 1, #chars do
                local r = (i - 1) // COLS + 1
                local c = (i - 1) % COLS + 1
                local cx = x + (c - 1) * cw
                local cy = y + r * CELL_H
                if memory.row == r and memory.col == c then
                    dl.focus_box(d, cx, cy, cw - 2, CELL_H - 2, 2)
                end
                local ch = chars:sub(i, i)
                local tw = theme.text_width(ch)
                d.draw_text(cx + (cw - 2 - tw) // 2,
                    cy + (CELL_H - 2 - theme.font_height()) // 2, ch, dl.c("TEXT"))
            end
        end,

        on_key = function(n, key)
            local s = key.special
            local rows = grid_rows(memory.page)
            if s == "LEFT" then
                memory.col = math.max(1, memory.col - 1)
            elseif s == "RIGHT" then
                local maxc = (memory.row == 0) and #PAGES or COLS
                memory.col = math.min(maxc, memory.col + 1)
            elseif s == "UP" then
                if memory.row > 0 then memory.row = memory.row - 1 else return nil end
            elseif s == "DOWN" then
                if memory.row < rows then memory.row = memory.row + 1 else return nil end
            else
                return nil
            end
            -- Clamp to a real cell on a short last row.
            if memory.row > 0 then
                local idx = (memory.row - 1) * COLS + memory.col
                if idx > cell_count(memory.page) then
                    memory.col = cell_count(memory.page) - (memory.row - 1) * COLS
                end
            elseif memory.col > #PAGES then
                memory.col = #PAGES
            end
            require("ezui.screen").invalidate()
            return "handled"
        end,

        on_activate = function(n, key)
            if memory.row == 0 then
                memory.page = memory.col
                memory.row, memory.col = 1, 1
                require("ezui.screen").invalidate()
                return "handled"
            end
            local idx = (memory.row - 1) * COLS + memory.col
            local ch = PAGES[memory.page].chars:sub(idx, idx)
            if ch ~= "" then pick(ch) end
            return "handled"
        end,

        -- Taps select the cell under the finger.
        on_touch_down = function(n, x, y) end,
        on_touch_up = function(n, x, y)
            local g = n._geom
            if not g then return end
            local r = (y - g.y) // CELL_H
            if r == 0 then
                local i = (x - g.x) // (g.w // #PAGES) + 1
                if i >= 1 and i <= #PAGES then
                    memory.page, memory.row, memory.col = i, 1, 1
                end
            else
                local c = (x - g.x) // (g.w // COLS) + 1
                local idx = (r - 1) * COLS + c
                local ch = PAGES[memory.page].chars:sub(idx, idx)
                if c >= 1 and c <= COLS and ch ~= "" then
                    memory.row, memory.col = r, c
                    pick(ch)
                    return
                end
            end
            require("ezui.screen").invalidate()
        end,
    })
end

--- Push the picker. The edit-mode flag is global, so it is cleared while
--- the picker is on top (its own grid must receive Enter); pop() restores it
--- for the caller via screen.caller_editing before a picked character is
--- delivered.
function Chars.open()
    local screen = require("ezui.screen")
    local focus = require("ezui.focus")
    screen.caller_editing = focus.editing
    focus.exit_edit()
    screen.push(screen.create(Chars, {}))
end

function Chars:build(state)
    return sheet.wrap(
        ui.vbox({ gap = 0 }, {
            ui.padding({ 0, 0, 4, 0 }, ui.text_widget("CHARACTERS", {
                font = "mono", color = "ACCENT" })),
            { type = "osk_keys", label = "Character picker" },
        }),
        { { "enter", "edit" }, { "ud", "move" }, { "back", "close" } })
end

function Chars:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then
        return "pop"
    end
    return nil
end

return Chars
