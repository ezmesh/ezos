-- ezui.game_hints: the hint bar for fullscreen games whose board fills
-- the panel, so a permanent bar would cover play (issue #503).
--
-- The bar is drawn see-through (glass) on the bottom edge for SHOW_MS
-- after arm() -- call it when the screen opens and when a new game
-- starts -- and whenever the caller passes force = true (game over,
-- paused). Outside those windows nothing is drawn.

local M = { SHOW_MS = 3000 }

local until_ms = 0
local timer_id = nil

--- Show the bar for `ms` milliseconds (default SHOW_MS) from now. A
--- one-shot timer redraws the screen when the window ends, so games
--- without a frame loop (solitaire, pixel fix) drop the bar on time.
--- @function arm(ms)
function M.arm(ms)
    ms = ms or M.SHOW_MS
    until_ms = ez.system.millis() + ms
    if timer_id then pcall(ez.system.cancel_timer, timer_id) end
    local ok, id = pcall(ez.system.set_timer, ms + 20, function()
        timer_id = nil
        require("ezui.screen").invalidate()
    end)
    timer_id = ok and id or nil
end

--- Hide the bar now (e.g. on the first move).
--- @function hide()
function M.hide()
    until_ms = 0
end

--- True while the bar should be drawn.
--- @function visible(force)
function M.visible(force)
    return force and true or ez.system.millis() < until_ms
end

--- Draw the bar on the bottom edge of (x, y, w, h) when visible.
--- Returns the bar's top y, or nil when nothing was drawn.
--- @function draw(d, x, y, w, h, hints, force)
function M.draw(d, x, y, w, h, hints, force)
    if not M.visible(force) then return nil end
    return require("ezui.dl").draw_bottom_hints(d, x, y, w, h, hints, true)
end

return M
