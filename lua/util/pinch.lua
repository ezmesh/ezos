-- util.pinch -- two-finger pan / pinch-zoom gesture math, no hardware deps.
--
-- The map widget feeds every multi-touch update (an array of {x, y}
-- points, sorted by track id) into update(). The tracker turns it into
-- incremental actions: a pan delta (how far the anchor point moved
-- since the last update, in screen pixels) and a whole number of zoom
-- steps. Map archives only hold integer zoom levels, so the spread
-- ratio is compared against thresholds instead of producing a
-- continuous scale: spreading the fingers to STEP_RATIO times the
-- reference distance is one zoom-in step, pinching to 1/STEP_RATIO is
-- one zoom-out step, and each step resets the reference distance to
-- the current spread so a long pinch can step several levels.
--
-- Whenever the number of fingers changes, the anchor and reference
-- distance are rebased without emitting an action, so lifting or
-- adding a finger never makes the map jump.
--
-- Host test: lua tools/tests/pinch.lua

local M = {}

-- Spread ratio for one zoom step. 1.5 keeps a comfortable thumb
-- movement (about 40 px from a 80 px start) per level.
M.STEP_RATIO = 1.5

-- Below this finger distance (px) the ratio is too noisy to act on;
-- the reference is rebased instead of producing zoom steps.
M.MIN_SPREAD = 24

local function anchor(pts)
    if #pts >= 2 then
        local a, b = pts[1], pts[2]
        local dx, dy = b.x - a.x, b.y - a.y
        return (a.x + b.x) / 2, (a.y + b.y) / 2, math.sqrt(dx * dx + dy * dy)
    end
    return pts[1].x, pts[1].y, nil
end

--- Create a gesture tracker.
--- @function new()
function M.new()
    return { n = 0 }
end

--- Feed the current contact set. Returns pan_dx, pan_dy (anchor
--- movement in px since the previous call), zoom_steps (positive =
--- zoom in) and the anchor point ax, ay the zoom should keep fixed.
--- @function update(g, pts)
function M.update(g, pts)
    local n = #pts
    if n == 0 then
        g.n, g.ax, g.ay, g.ref = 0, nil, nil, nil
        return 0, 0, 0, nil, nil
    end
    local ax, ay, spread = anchor(pts)
    local key = n >= 2 and 2 or 1
    if g.n ~= key then
        g.n, g.ax, g.ay, g.ref = key, ax, ay, spread
        return 0, 0, 0, ax, ay
    end
    local dx, dy = ax - g.ax, ay - g.ay
    g.ax, g.ay = ax, ay
    local steps = 0
    if spread then
        if not g.ref or g.ref < M.MIN_SPREAD or spread < M.MIN_SPREAD then
            g.ref = spread
        else
            local ratio = spread / g.ref
            if ratio >= M.STEP_RATIO then
                steps = math.max(1, math.floor(math.log(ratio) / math.log(M.STEP_RATIO) + 1e-9))
                g.ref = spread
            elseif ratio <= 1 / M.STEP_RATIO then
                steps = -math.max(1, math.floor(math.log(1 / ratio) / math.log(M.STEP_RATIO) + 1e-9))
                g.ref = spread
            end
        end
    end
    return dx, dy, steps, ax, ay
end

--- New view center (tile units) after zooming by `steps` levels while
--- keeping the world point under the anchor fixed on screen. cx, cy:
--- center in tile coordinates at the old zoom; mx, my: anchor offset
--- from the widget center in px; tile: tile edge in px.
--- @function zoom_center(cx, cy, mx, my, steps, tile)
function M.zoom_center(cx, cy, mx, my, steps, tile)
    local f = 2 ^ steps
    local ox, oy = mx / tile, my / tile
    return (cx + ox) * f - ox, (cy + oy) * f - oy
end

return M
