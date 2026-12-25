-- Minesweeper: Classic minesweeper game
-- Arrow keys to move, Enter to reveal, F to flag, R to restart, Q to quit.

local theme = require("ezui.theme")
local node_mod = require("ezui.node")
local screen_mod = require("ezui.screen")
local dl = require("ezui.dl")

local Minesweeper = { title = "Minesweeper", fixed_text = true, fullscreen = true }

-- Game constants
-- Board sizing: the cell stays 18 px (the digit and flag glyphs are
-- drawn for that size) and the panel decides how many rows and columns
-- fit. The board starts GRID_Y px down (title row) and must end above
-- the hint bar with 4 px to spare; 16 px of side margin is kept on each
-- side. On 320x240 this gives the classic 16x10 board. Mine density is
-- held at the 320x240 ratio of 25 mines per 160 cells.
local CELL = 18
local GRID_Y = 24
local SCREEN_W, SCREEN_H = theme.SCREEN_W, theme.SCREEN_H
local HINT_H = theme.METRICS.normal.HINT_H
local COLS = math.max(6, math.floor((SCREEN_W - 32) / CELL))
local ROWS = math.max(4, math.floor((SCREEN_H - GRID_Y - HINT_H - 4) / CELL))
local MINES = math.max(5, math.floor(25 * COLS * ROWS / 160 + 0.5))
local grid = {}      -- grid[r][c] = { mine=bool, revealed=bool, flagged=bool, count=int }
local cursor_r, cursor_c = 1, 1
local game_over = false
local game_won = false
local first_reveal = true  -- mines placed on first reveal to avoid instant death

local function rgb(r, g, b) return ez.display.rgb(r, g, b) end

-- Initialize empty grid (no mines yet)
local function init_grid()
    grid = {}
    for r = 1, ROWS do
        grid[r] = {}
        for c = 1, COLS do
            grid[r][c] = { mine = false, revealed = false, flagged = false, count = 0 }
        end
    end
    cursor_r, cursor_c = 1, 1
    game_over = false
    game_won = false
    first_reveal = true
end

-- Place mines randomly, keeping a safe zone around (safe_r, safe_c)
local function place_mines(safe_r, safe_c)
    local placed = 0
    math.randomseed(ez.system.millis())
    while placed < MINES do
        local r = math.random(1, ROWS)
        local c = math.random(1, COLS)
        if not grid[r][c].mine and (math.abs(r - safe_r) > 1 or math.abs(c - safe_c) > 1) then
            grid[r][c].mine = true
            placed = placed + 1
        end
    end
    -- Compute neighbor mine counts for every cell
    for r = 1, ROWS do
        for c = 1, COLS do
            local count = 0
            for dr = -1, 1 do
                for dc = -1, 1 do
                    local nr, nc = r + dr, c + dc
                    if nr >= 1 and nr <= ROWS and nc >= 1 and nc <= COLS and grid[nr][nc].mine then
                        count = count + 1
                    end
                end
            end
            grid[r][c].count = count
        end
    end
end

-- Flood-fill reveal: recursively reveals zero-count neighbors
local function reveal(r, c)
    if r < 1 or r > ROWS or c < 1 or c > COLS then return end
    local cell = grid[r][c]
    if cell.revealed or cell.flagged then return end
    cell.revealed = true
    if cell.mine then
        game_over = true
        return
    end
    if cell.count == 0 then
        for dr = -1, 1 do
            for dc = -1, 1 do
                if dr ~= 0 or dc ~= 0 then
                    reveal(r + dr, c + dc)
                end
            end
        end
    end
end

-- Win when all non-mine cells are revealed
local function check_win()
    for r = 1, ROWS do
        for c = 1, COLS do
            local cell = grid[r][c]
            if not cell.mine and not cell.revealed then return end
        end
    end
    game_won = true
    game_over = true
end

-- Register custom drawing handler for the minesweeper board
if not node_mod.handler("minesweeper_view") then
    node_mod.register("minesweeper_view", {
        measure = function(n, max_w, max_h) return SCREEN_W, SCREEN_H end,
        draw = function(n, d, x, y, w, h)
            local floor = math.floor
            d.fill_rect(x, y, SCREEN_W, SCREEN_H, rgb(40, 40, 50))

            -- Title bar text changes based on game state
            theme.set_font("small")
            local title = game_won and "YOU WIN!" or (game_over and "GAME OVER" or "Minesweeper")
            local title_c = game_won and rgb(50, 220, 50) or (game_over and rgb(220, 50, 50) or rgb(220, 220, 220))
            d.draw_text(x + floor((SCREEN_W - theme.text_width(title)) / 2), y + 4, title, title_c)

            -- Remaining mines counter (mines minus flags placed)
            theme.set_font("ark10")
            local flags = 0
            for r = 1, ROWS do
                for c = 1, COLS do
                    if grid[r][c].flagged then flags = flags + 1 end
                end
            end
            d.draw_text(x + 4, y + 6, (MINES - flags) .. " mines", rgb(180, 180, 180))

            -- Grid origin, centered horizontally below the title bar
            local gx = x + floor((SCREEN_W - COLS * CELL) / 2)
            local gy = y + GRID_Y

            -- Colors for neighbor count digits 1-8
            local num_colors = {
                rgb(60, 60, 220),   -- 1: blue
                rgb(0, 130, 0),     -- 2: green
                rgb(220, 50, 50),   -- 3: red
                rgb(0, 0, 150),     -- 4: dark blue
                rgb(150, 0, 0),     -- 5: dark red
                rgb(0, 130, 130),   -- 6: teal
                rgb(50, 50, 50),    -- 7: black
                rgb(130, 130, 130), -- 8: gray
            }

            for r = 1, ROWS do
                for c = 1, COLS do
                    local cx = gx + (c - 1) * CELL
                    local cy = gy + (r - 1) * CELL
                    local cell = grid[r][c]

                    if cell.revealed then
                        if cell.mine then
                            -- Exploded mine: red background with mine icon
                            d.fill_rect(cx + 1, cy + 1, CELL - 2, CELL - 2, rgb(200, 50, 50))
                            d.fill_circle(cx + CELL / 2, cy + CELL / 2, 6, rgb(30, 30, 30))
                            d.fill_rect(cx + CELL / 2 - 1, cy + 3, 2, CELL - 6, rgb(30, 30, 30))
                            d.fill_rect(cx + 3, cy + CELL / 2 - 1, CELL - 6, 2, rgb(30, 30, 30))
                        else
                            -- Revealed safe cell: flat background with optional count
                            d.fill_rect(cx + 1, cy + 1, CELL - 2, CELL - 2, rgb(180, 180, 190))
                            if cell.count > 0 then
                                theme.set_font("small")
                                local txt = tostring(cell.count)
                                local tw = theme.text_width(txt)
                                d.draw_text(cx + floor((CELL - tw) / 2), cy + 5, txt, num_colors[cell.count] or rgb(0, 0, 0))
                            end
                        end
                    else
                        -- Unrevealed cell: 3D raised button appearance
                        d.fill_rect(cx + 1, cy + 1, CELL - 2, CELL - 2, rgb(120, 120, 140))
                        d.draw_hline(cx + 1, cy + 1, CELL - 2, rgb(160, 160, 180))
                        d.fill_rect(cx + 1, cy + 1, 1, CELL - 2, rgb(160, 160, 180))
                        d.draw_hline(cx + 1, cy + CELL - 2, CELL - 2, rgb(80, 80, 100))
                        d.fill_rect(cx + CELL - 2, cy + 1, 1, CELL - 2, rgb(80, 80, 100))

                        if cell.flagged then
                            -- Flag marker: red triangle with pole
                            d.fill_triangle(cx + 8, cy + 4, cx + 8, cy + 14, cx + 17, cy + 9, rgb(220, 40, 40))
                            d.fill_rect(cx + 8, cy + 14, 1, 4, rgb(50, 50, 50))
                        end

                        -- On game over, reveal unflagged mine positions
                        if game_over and cell.mine and not cell.flagged then
                            d.fill_circle(cx + CELL / 2, cy + CELL / 2, 5, rgb(60, 60, 60))
                        end
                    end

                    -- Cell border
                    d.draw_rect(cx, cy, CELL, CELL, rgb(60, 60, 70))
                end
            end

            -- Cursor highlight (accent double border, like focus elsewhere)
            if not game_over then
                local cx = gx + (cursor_c - 1) * CELL
                local cy = gy + (cursor_r - 1) * CELL
                local acc = theme.color("ACCENT")
                d.draw_rect(cx, cy, CELL, CELL, acc)
                d.draw_rect(cx + 1, cy + 1, CELL - 2, CELL - 2, acc)
            end

            -- Hint bar on the bottom edge (the grid ends above it).
            if not game_over then
                dl.draw_bottom_hints(d, x, y, SCREEN_W, SCREEN_H, { { "enter", "reveal" },
                    { "f", "flag" }, { "m", "mouse" }, { "r", "new" }, { "back", "quit" } })
            else
                dl.draw_bottom_hints(d, x, y, SCREEN_W, SCREEN_H,
                    { { "r", "new game" }, { "back", "quit" } })
            end
        end,
    })
end

function Minesweeper:build(state)
    return { type = "minesweeper_view" }
end

-- Map a screen coordinate back to a board (row, col), or nil if the
-- point falls outside the playfield. Mirrors the gx/gy origin and
-- CELL stride used in the draw call so the touch and the visual stay
-- in sync if either ever moves.
local function cell_at(sx, sy)
    local gx = math.floor((SCREEN_W - COLS * CELL) / 2)
    local gy = GRID_Y
    if sx < gx or sy < gy then return nil end
    local c = math.floor((sx - gx) / CELL) + 1
    local r = math.floor((sy - gy) / CELL) + 1
    if r < 1 or r > ROWS or c < 1 or c > COLS then return nil end
    return r, c
end

local function on_tap(_, data)
    -- No per-frame redraw on this screen: every input redraws itself.
    screen_mod.invalidate()
    if game_over or type(data) ~= "table" then return end
    local r, c = cell_at(data.x, data.y)
    if not r then return end
    cursor_r, cursor_c = r, c
    if grid[r][c].flagged then return end
    if first_reveal then
        place_mines(r, c)
        first_reveal = false
    end
    reveal(r, c)
    if not game_over then check_win() end
end

local function on_long_press(_, data)
    -- No per-frame redraw on this screen: every input redraws itself.
    screen_mod.invalidate()
    if game_over or type(data) ~= "table" then return end
    local r, c = cell_at(data.x, data.y)
    if not r then return end
    cursor_r, cursor_c = r, c
    local cell = grid[r][c]
    if not cell.revealed then cell.flagged = not cell.flagged end
end

-- Mouse-mode hover: as the on-screen cursor crosses a cell, point
-- the game cursor at it so the user can press F (flag) without
-- needing a long-press. Only runs in mouse mode -- in direct touch
-- mode a moving finger is a drag, not a hover, and following it
-- would just whip the yellow cell highlight around the board
-- between intentional clicks.
local function on_touch_move(_, _data)
    -- No per-frame redraw on this screen: every input redraws itself.
    screen_mod.invalidate()
    if game_over then return end
    local ti = require("ezui.touch_input")
    if ti.is_locked() or ti.is_wake_event() then return end
    if not ti.mouse_mode then return end
    local r, c = cell_at(ti.cursor_x, ti.cursor_y)
    if r then cursor_r, cursor_c = r, c end
end

function Minesweeper:on_enter(resumed)
    -- resumed = true after an overlay is popped: keep the board in play.
    -- The subscriptions below live until on_exit.
    if resumed then return end
    init_grid()
    -- Touch / mouse input. touch/tap = reveal, touch/long_press = flag.
    -- Both events are synthesised by ezui.touch_input regardless of
    -- whether the user is in direct or mouse mode, so the same
    -- handlers work either way. The third subscription pulls the
    -- cell highlight along under the mouse cursor so F flags
    -- whatever's hovered.
    -- Gate on blocked(): the bus also delivers taps to this screen while
    -- a dialog or menu sheet covers it (issue #456).
    local me = self
    local ti = require("ezui.touch_input")
    local function gated(fn)
        return function(topic, data)
            if ti.blocked(me) then return end
            fn(topic, data)
        end
    end
    self._sub_tap  = ez.bus.subscribe("touch/tap",        gated(on_tap))
    self._sub_long = ez.bus.subscribe("touch/long_press", gated(on_long_press))
    self._sub_move = ez.bus.subscribe("touch/move",       gated(on_touch_move))
end

function Minesweeper:on_exit()
    if self._sub_tap  then ez.bus.unsubscribe(self._sub_tap)  end
    if self._sub_long then ez.bus.unsubscribe(self._sub_long) end
    if self._sub_move then ez.bus.unsubscribe(self._sub_move) end
    self._sub_tap, self._sub_long, self._sub_move = nil, nil, nil
end


function Minesweeper:handle_key(key)
    if key.character == "q" or (key.special == "ESCAPE" or key.special == "BACKSPACE") then return "pop" end
    if key.character == "r" then
        init_grid()
        return "handled"
    end
    -- M toggles mouse mode in-game so the user can flip between
    -- direct keyboard play and the cursor-aim-then-press-F flow
    -- without leaving the board. Honoured even after game-over so
    -- you can switch styles before starting a fresh round.
    -- Plain M only -- Alt+M is reserved for the global action-menu
    -- chord and screens may want to expose a :menu() in the future.
    if key.character == "m" and not key.alt then
        require("ezui.touch_input").toggle_mouse_mode()
        screen_mod.invalidate()
        return "handled"
    end
    if game_over then return "handled" end

    if key.special == "UP" then cursor_r = math.max(1, cursor_r - 1)
    elseif key.special == "DOWN" then cursor_r = math.min(ROWS, cursor_r + 1)
    elseif key.special == "LEFT" then cursor_c = math.max(1, cursor_c - 1)
    elseif key.special == "RIGHT" then cursor_c = math.min(COLS, cursor_c + 1)
    elseif key.special == "ENTER" or key.character == " " then
        if not grid[cursor_r][cursor_c].flagged then
            if first_reveal then
                place_mines(cursor_r, cursor_c)
                first_reveal = false
            end
            reveal(cursor_r, cursor_c)
            if not game_over then check_win() end
        end
    elseif key.character == "f" then
        local cell = grid[cursor_r][cursor_c]
        if not cell.revealed then
            cell.flagged = not cell.flagged
        end
    end
    return "handled"
end

-- Actions sheet (Alt+M, or hold the top-right corner on touch). Lists
-- the letter shortcuts so trackball and touch players reach them too.
function Minesweeper:menu()
    local me = self
    local function press(ch)
        return function()
            me:handle_key({ character = ch })
            screen_mod.invalidate()
        end
    end
    return {
        { title = "New game", key = "r", on_press = press("r") },
        { title = "Flag / unflag cell", key = "f", disabled = game_over,
          on_press = press("f") },
        { title = "Toggle mouse mode", key = "m", on_press = press("m") },
    }
end

return Minesweeper
