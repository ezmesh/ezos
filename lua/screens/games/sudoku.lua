-- Sudoku: Classic 9x9 number puzzle
-- Arrow keys to move, 1-9 to place, 0/Delete to clear, R to restart, Q to quit.
-- Touch: tap a cell to select it, then a key in the side digit strip.

local theme = require("ezui.theme")
local node_mod = require("ezui.node")
local screen_mod = require("ezui.screen")
local dl = require("ezui.dl")

local Sudoku = { title = "Sudoku", fixed_text = true, fullscreen = true }

-- Board sizing. The grid starts GRID_Y px down (below the title) and
-- must end 4 px above the hint bar. Each side of the grid keeps
-- SIDE_RESERVE px for the touch digit strip. CELL is the largest size
-- up to 22 px that satisfies both, so 320x240 keeps its 22 px cells
-- (grid 198 px, left edge at x = 61) and smaller panels shrink the
-- grid. The grid is centred horizontally; the leftover is background.
local SCREEN_W, SCREEN_H = theme.SCREEN_W, theme.SCREEN_H
local GRID_Y = 22
local SIDE_RESERVE = 61
local CELL = math.max(8, math.min(22,
    math.floor((SCREEN_H - GRID_Y - theme.METRICS.normal.HINT_H - 4) / 9),
    math.floor((SCREEN_W - 2 * SIDE_RESERVE) / 9)))
local GRID_X = math.floor((SCREEN_W - 9 * CELL) / 2)
-- Digits use the "small" font while cells are big enough for it and
-- drop to "tiny" on shrunken grids; DIGIT_DY is the 4 px top inset of
-- the 22 px cell scaled to the actual cell.
local DIGIT_FONT = CELL >= 18 and "small" or "tiny"
local DIGIT_DY = math.floor(4 * CELL / 22)

-- Touch digit strip (issue #548): two columns of five keys in the side
-- margins beside the grid, 1-5 on the left and 6-9 plus Clear on the
-- right, so a cell can be filled by touch without opening the menu.
-- The keys sit 9 px outside the grid edges; five KEY_STEPs span the
-- grid height plus 2 px (40 px steps at the 22 px cell), and each key
-- leaves a 6 px gap to the next.
local KEY_W = math.min(44, SIDE_RESERVE - 17)
local KEY_STEP = math.floor((9 * CELL + 2) / 5)
local KEY_H = KEY_STEP - 6
local KEY_LEFT_X = GRID_X - 9 - KEY_W
local KEY_RIGHT_X = GRID_X + 9 * CELL + 9
local KEY_Y = GRID_Y + 2

-- Returns the strip key at slot i (1..10): x, y and the character it
-- types ("0" = clear, same as the keyboard shortcut).
local function strip_key(i)
    local col = math.floor((i - 1) / 5)
    local row = (i - 1) % 5
    local x = col == 0 and KEY_LEFT_X or KEY_RIGHT_X
    local ch = i == 10 and "0" or tostring(i)
    return x, KEY_Y + row * KEY_STEP, ch
end

local board = {}    -- board[r][c] = number (0 = empty)
local given = {}    -- given[r][c] = true if pre-filled
local cursor_r, cursor_c = 1, 1
local solved = false
local conflict = {}  -- conflict[r][c] = true if cell has conflict

local function rgb(r, g, b) return ez.display.rgb(r, g, b) end

-- Check if placing val at (r,c) is valid (no duplicate in row, column, or 3x3 box)
local function is_valid(b, r, c, val)
    for i = 1, 9 do
        if i ~= c and b[r][i] == val then return false end
        if i ~= r and b[i][c] == val then return false end
    end
    local br = math.floor((r - 1) / 3) * 3
    local bc = math.floor((c - 1) / 3) * 3
    for dr = 1, 3 do
        for dc = 1, 3 do
            local nr, nc = br + dr, bc + dc
            if (nr ~= r or nc ~= c) and b[nr][nc] == val then return false end
        end
    end
    return true
end

-- Solve board with backtracking, trying values in random order for puzzle generation.
-- Returns true if a complete valid solution was found.
local function solve(b, iters)
    iters[1] = iters[1] + 1
    if iters[1] > 5000 then return false end
    for r = 1, 9 do
        for c = 1, 9 do
            if b[r][c] == 0 then
                local order = {1, 2, 3, 4, 5, 6, 7, 8, 9}
                for i = 9, 2, -1 do
                    local j = math.random(1, i)
                    order[i], order[j] = order[j], order[i]
                end
                for _, val in ipairs(order) do
                    if is_valid(b, r, c, val) then
                        b[r][c] = val
                        if solve(b, iters) then return true end
                        b[r][c] = 0
                    end
                end
                return false
            end
        end
    end
    return true  -- all cells filled
end

-- Generate a new puzzle by building a complete solution and removing cells
local function generate()
    math.randomseed(ez.system.millis())
    board = {}
    given = {}
    conflict = {}
    for r = 1, 9 do
        board[r] = {}
        given[r] = {}
        conflict[r] = {}
        for c = 1, 9 do
            board[r][c] = 0
            given[r][c] = false
            conflict[r][c] = false
        end
    end

    -- Fill the three diagonal 3x3 boxes independently (they share no row/column constraints)
    for box = 0, 2 do
        local nums = {1, 2, 3, 4, 5, 6, 7, 8, 9}
        for i = 9, 2, -1 do
            local j = math.random(1, i)
            nums[i], nums[j] = nums[j], nums[i]
        end
        local idx = 1
        for r = 1, 3 do
            for c = 1, 3 do
                board[box * 3 + r][box * 3 + c] = nums[idx]
                idx = idx + 1
            end
        end
    end

    -- Fill remaining cells with backtracking
    local iters = {0}
    if not solve(board, iters) then
        return generate()
    end

    -- Remove 42 cells to create the puzzle (leaving ~39 clues)
    local cells = {}
    for r = 1, 9 do
        for c = 1, 9 do
            cells[#cells + 1] = {r, c}
            given[r][c] = true
        end
    end
    for i = #cells, 2, -1 do
        local j = math.random(1, i)
        cells[i], cells[j] = cells[j], cells[i]
    end
    local to_remove = 42
    for i = 1, to_remove do
        local r, c = cells[i][1], cells[i][2]
        board[r][c] = 0
        given[r][c] = false
    end

    cursor_r, cursor_c = 1, 1
    solved = false
end

-- Mark all cells that violate Sudoku constraints
local function update_conflicts()
    for r = 1, 9 do
        for c = 1, 9 do
            conflict[r][c] = false
        end
    end
    for r = 1, 9 do
        for c = 1, 9 do
            if board[r][c] ~= 0 and not is_valid(board, r, c, board[r][c]) then
                conflict[r][c] = true
            end
        end
    end
end

-- Check if every cell is filled with no conflicts remaining
local function check_solved()
    for r = 1, 9 do
        for c = 1, 9 do
            if board[r][c] == 0 or conflict[r][c] then return end
        end
    end
    solved = true
end

-- Register custom drawing handler for the Sudoku board
if not node_mod.handler("sudoku_view") then
    node_mod.register("sudoku_view", {
        measure = function(n, max_w, max_h) return SCREEN_W, SCREEN_H end,
        draw = function(n, d, x, y, w, h)
            local floor = math.floor
            d.fill_rect(x, y, SCREEN_W, SCREEN_H, rgb(25, 25, 35))

            -- Title bar
            theme.set_font("small")
            local title = solved and "SOLVED!" or "Sudoku"
            local tc = solved and rgb(50, 220, 50) or rgb(220, 220, 220)
            d.draw_text(x + floor((SCREEN_W - theme.text_width(title)) / 2), y + 4, title, tc)

            local gx = x + GRID_X
            local gy = y + GRID_Y

            -- Draw cells
            for r = 1, 9 do
                for c = 1, 9 do
                    local cx = gx + (c - 1) * CELL
                    local cy = gy + (r - 1) * CELL

                    -- Cell background color depends on state
                    local bg
                    if conflict[r][c] then
                        bg = rgb(80, 30, 30)
                    elseif r == cursor_r and c == cursor_c and not solved then
                        bg = rgb(60, 60, 90)
                    elseif given[r][c] then
                        bg = rgb(45, 45, 55)
                    else
                        bg = rgb(35, 35, 45)
                    end
                    d.fill_rect(cx + 1, cy + 1, CELL - 2, CELL - 2, bg)

                    -- Draw the number if the cell is not empty
                    if board[r][c] ~= 0 then
                        theme.set_font(DIGIT_FONT)
                        local txt = tostring(board[r][c])
                        local tw = theme.text_width(txt)
                        local nc
                        if given[r][c] then
                            nc = rgb(200, 200, 210)
                        elseif conflict[r][c] then
                            nc = rgb(255, 80, 80)
                        else
                            nc = rgb(100, 160, 255)
                        end
                        d.draw_text(cx + floor((CELL - tw) / 2), cy + DIGIT_DY, txt, nc)
                    end
                end
            end

            -- Grid lines: thick borders for 3x3 box boundaries, thin for individual cells
            local thin = rgb(60, 60, 80)
            local thick = rgb(140, 140, 160)
            for i = 0, 9 do
                local lc = (i % 3 == 0) and thick or thin
                -- Horizontal lines
                d.draw_hline(gx, gy + i * CELL, 9 * CELL, lc)
                if i % 3 == 0 then
                    d.draw_hline(gx, gy + i * CELL + 1, 9 * CELL, lc)
                end
                -- Vertical lines
                d.fill_rect(gx + i * CELL, gy, 1, 9 * CELL, lc)
                if i % 3 == 0 then
                    d.fill_rect(gx + i * CELL + 1, gy, 1, 9 * CELL, lc)
                end
            end

            -- Cursor highlight (accent double border around selected cell)
            if not solved then
                local cx = gx + (cursor_c - 1) * CELL
                local cy = gy + (cursor_r - 1) * CELL
                local acc = theme.color("ACCENT")
                d.draw_rect(cx, cy, CELL, CELL, acc)
                d.draw_rect(cx + 1, cy + 1, CELL - 2, CELL - 2, acc)
            end

            -- Touch digit strip
            for i = 1, 10 do
                local kx, ky, ch = strip_key(i)
                d.fill_rect(x + kx, y + ky, KEY_W, KEY_H, rgb(45, 45, 60))
                d.draw_rect(x + kx, y + ky, KEY_W, KEY_H, rgb(90, 90, 110))
                local label = ch == "0" and "Clr" or ch
                theme.set_font(ch == "0" and "ark10" or "small")
                local tw = theme.text_width(label)
                local th = theme.font_height()
                d.draw_text(x + kx + floor((KEY_W - tw) / 2), y + ky + floor((KEY_H - th) / 2),
                    label, ch == "0" and rgb(220, 140, 140) or rgb(100, 160, 255))
            end

            -- Hint bar on the bottom edge (the grid ends above it).
            if solved then
                dl.draw_bottom_hints(d, x, y, SCREEN_W, SCREEN_H,
                    { { "r", "new puzzle", "new" }, { "back", "quit" } })
            else
                dl.draw_bottom_hints(d, x, y, SCREEN_W, SCREEN_H, { { "1-9", "place" },
                    { "0", "clear" }, { "r", "new" }, { "back", "quit" } })
            end
        end,
    })
end

function Sudoku:build(state)
    return { type = "sudoku_view" }
end

-- Map a tap to a grid cell (r, c) or a strip key character. Mirrors the
-- GRID_X/GRID_Y/CELL and strip_key() geometry used by the draw handler.
local function hit(sx, sy)
    local c = math.floor((sx - GRID_X) / CELL) + 1
    local r = math.floor((sy - GRID_Y) / CELL) + 1
    if sx >= GRID_X and sy >= GRID_Y and r >= 1 and r <= 9 and c >= 1 and c <= 9 then
        return r, c
    end
    for i = 1, 10 do
        local kx, ky, ch = strip_key(i)
        if sx >= kx and sx < kx + KEY_W and sy >= ky and sy < ky + KEY_H then
            return nil, nil, ch
        end
    end
end

function Sudoku:on_enter(resumed)
    -- resumed = true after an overlay (dialog, menu sheet, lockscreen) is
    -- popped: keep the game in progress instead of starting a new one.
    -- The tap subscription below lives until on_exit.
    if resumed then return end
    generate()
    local me = self
    local ti = require("ezui.touch_input")
    self._sub_tap = ez.bus.subscribe("touch/tap", function(_, data)
        -- blocked(): the bus still delivers taps while a dialog or menu
        -- sheet covers this screen (issue #456).
        if ti.blocked(me) or type(data) ~= "table" then return end
        local r, c, ch = hit(data.x, data.y)
        if r and not solved then
            cursor_r, cursor_c = r, c
        elseif ch then
            me:handle_key({ character = ch })
        else
            return
        end
        screen_mod.invalidate()
    end)
end

function Sudoku:on_exit()
    if self._sub_tap then ez.bus.unsubscribe(self._sub_tap) end
    self._sub_tap = nil
end


function Sudoku:handle_key(key)
    if key.character == "q" or (key.special == "ESCAPE" or key.special == "BACKSPACE") then return "pop" end
    if key.character == "r" then
        generate()
        return "handled"
    end
    if solved then return "handled" end

    if key.special == "UP" then cursor_r = math.max(1, cursor_r - 1)
    elseif key.special == "DOWN" then cursor_r = math.min(9, cursor_r + 1)
    elseif key.special == "LEFT" then cursor_c = math.max(1, cursor_c - 1)
    elseif key.special == "RIGHT" then cursor_c = math.min(9, cursor_c + 1)
    elseif key.character and key.character >= "1" and key.character <= "9" then
        if not given[cursor_r][cursor_c] then
            board[cursor_r][cursor_c] = tonumber(key.character)
            update_conflicts()
            check_solved()
        end
    elseif key.character == "0" or key.special == "DELETE" then
        if not given[cursor_r][cursor_c] then
            board[cursor_r][cursor_c] = 0
            update_conflicts()
        end
    end
    return "handled"
end

-- Actions sheet (Alt+M, or hold the top-right corner on touch). Lists
-- the letter and digit shortcuts so trackball and touch players can
-- fill the selected cell without the keyboard's alt layer.
function Sudoku:menu()
    local me = self
    local function press(ch)
        return function()
            me:handle_key({ character = ch })
            require("ezui.screen").invalidate()
        end
    end
    local items = {
        { title = "New puzzle", key = "r", on_press = press("r") },
    }
    if not solved then
        for d = 1, 9 do
            local ch = tostring(d)
            items[#items + 1] = { title = "Place " .. ch, key = ch, on_press = press(ch) }
        end
        items[#items + 1] = { title = "Clear cell", key = "0", on_press = press("0") }
    end
    return items
end

return Sudoku
