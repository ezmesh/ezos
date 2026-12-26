-- ezui.widgets.map_view: Reusable map tile viewer node.
-- Consumes a services/map_archive handle; draws tiles with parent-tile fallback,
-- overlays labels filtered by viewport, and exposes a project(lat, lon) helper
-- to overlay_fn for pins/GPS dots.
--
-- Usage:
--   require("ezui.widgets.map_view")  -- registers the node type
--   {
--       type = "map_view",
--       archive = my_archive,
--       center_lat = 50.85, center_lon = 5.69, zoom = 10,
--       show_labels = true,
--       on_move = function(lat, lon, z) ... end,
--       overlay_fn = function(d, x, y, w, h, project) ... end,
--   }

local node        = require("ezui.node")
local theme       = require("ezui.theme")
local map_archive = require("services.map_archive")

local TILE_SIZE = map_archive.TILE_SIZE
local pinch       = require("util.pinch")

-- Label layout limits. MAX_LABELS caps how many names one view draws
-- (each costs five glyph passes for the halo). LAYOUT_BUCKET is the
-- pan distance in px after which the cached layout is recomputed;
-- LAYOUT_MARGIN is laid out beyond each viewport edge so labels
-- entering the view during that pan are already placed. CULL_CELL is
-- the collision grid cell size in px.
-- MAX_LABELS and LABEL_GAP keep a city view readable (issue #540):
-- at most ~10 names per view, and no two closer than LABEL_GAP px, so
-- names spread over the view instead of packing around one city and
-- leave room for the peer pins.
local MAX_LABELS    = 10
local LABEL_GAP     = 14
local LAYOUT_BUCKET = 64
local LAYOUT_MARGIN = 96
local CULL_CELL     = 32

-- Pan step in screen pixels per keypress. Scaled by zoom so coarse zooms don't
-- feel glacial. The old viewer used 0.1 tile units ≈ 26 pixels; we match that.
local PAN_STEP_PIXELS = 26

-- Label fonts by type id (matches config.py: 0=city, 1=town, 2=village,
-- 3=suburb, 4=road, 5=water). Inks are resolved per-frame from the active
-- theme's map palette so a T-toggle from light to dark flips both the
-- tile colors and the labels in the same frame.
-- Ark Pixel proportional faces: cities in the 12 px face (drawn bold
-- through label_bold_cities), everything else in the 10 px face. The
-- Spleen 12x24 city face covered several tiles' worth of map per name.
local LABEL_FONT = {
    [0] = "ark12",  -- City
    [1] = "ark12",  -- Town
    [2] = "ark10",  -- Village
    [3] = "ark10",  -- Suburb
    [4] = "ark10",  -- Road
    [5] = "ark10",  -- Water body
}
local DEFAULT_FONT = "ark10"

-- 4-direction halo: cardinal neighbours only. Drops diagonal passes (4 fewer
-- draw_text calls per label) for ~45% less label-render time, at the cost of
-- slightly weaker corner contrast.
local HALO_OFFSETS = { {0,-1},{-1,0},{1,0},{0,1} }
local HALO_COUNT   = 4

local label_layout  -- defined below the projection helpers

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

-- Convert a lat/lon + zoom into screen pixel coords relative to the widget's
-- (x, y) top-left. Returns nil if no archive is attached (defensive for first
-- frame during async setup).
local function make_projector(n, x, y, w, h)
    local cx_tile, cy_tile = map_archive.lat_lon_to_tile(
        n.center_lat or 0, n.center_lon or 0, n.zoom or 0)
    local origin_tile_x = cx_tile - w / (2 * TILE_SIZE)
    local origin_tile_y = cy_tile - h / (2 * TILE_SIZE)
    return function(lat, lon)
        local tx, ty = map_archive.lat_lon_to_tile(lat, lon, n.zoom or 0)
        return x + (tx - origin_tile_x) * TILE_SIZE,
               y + (ty - origin_tile_y) * TILE_SIZE
    end, origin_tile_x, origin_tile_y
end

-- Apply a screen-pixel pan. Recomputes center_lat/lon via projection so later
-- frames pick up the new viewport.
local function pan_by_pixels(n, dx, dy)
    local tiles = 2 ^ (n.zoom or 0)
    local dx_tiles = dx / TILE_SIZE
    local dy_tiles = dy / TILE_SIZE
    local cx_tile, cy_tile = map_archive.lat_lon_to_tile(
        n.center_lat or 0, n.center_lon or 0, n.zoom or 0)
    local new_x = clamp(cx_tile + dx_tiles, 0, tiles)
    local new_y = clamp(cy_tile + dy_tiles, 0, tiles)
    local lat, lon = map_archive.tile_to_lat_lon(new_x, new_y, n.zoom or 0)
    n.center_lat = lat
    n.center_lon = lon
    if n.on_move then n.on_move(lat, lon, n.zoom or 0) end
end

-- Change zoom by `steps` levels while keeping the world point under
-- screen offset (mx, my) from the widget center fixed (pinch anchor).
-- Steps past the archive's zoom range are clamped. Returns true when
-- the zoom changed.
local function zoom_around(n, steps, mx, my)
    local arc = n.archive
    if not arc or steps == 0 then return false end
    local z = n.zoom or 0
    local nz = clamp(z + steps, arc.header.min_zoom, arc.header.max_zoom)
    if nz == z then return false end
    local cx, cy = map_archive.lat_lon_to_tile(n.center_lat or 0, n.center_lon or 0, z)
    local ncx, ncy = pinch.zoom_center(cx, cy, mx, my, nz - z, TILE_SIZE)
    local tiles = 2 ^ nz
    n.center_lat, n.center_lon = map_archive.tile_to_lat_lon(
        clamp(ncx, 0, tiles), clamp(ncy, 0, tiles), nz)
    n.zoom = nz
    arc:invalidate_missing()
    if n.on_move then n.on_move(n.center_lat, n.center_lon, nz) end
    return true
end

local function set_zoom(n, new_zoom)
    local arc = n.archive
    if not arc then return end
    local zmin = arc.header.min_zoom
    local zmax = arc.header.max_zoom
    new_zoom = clamp(new_zoom, zmin, zmax)
    if new_zoom == n.zoom then return end
    n.zoom = new_zoom
    -- Zoom change invalidates the negative cache (a tile missing at z=10 may
    -- exist at z=11). The LRU stays: those tiles are legitimately different.
    arc:invalidate_missing()
    if n.on_move then n.on_move(n.center_lat, n.center_lon, n.zoom) end
end

-- Tap-to-recenter helper. Takes the map_view node and a screen-space
-- tap point; if the tap falls within the widget's last-drawn bounds,
-- pans the viewport so the tapped point ends up under the crosshair.
-- Caller is responsible for invalidating the screen so the new center
-- renders. Returns true when the tap was consumed, false when it fell
-- outside the widget.
--
-- Also exported on the module for screens that want to drive it from
-- their own input path (long-press menu, programmatic recenter).
--- Recenter the map using a point in screen pixel coordinates.
--- @function recenter_on_screen_point(n, sx, sy)
local function recenter_on_screen_point(n, sx, sy)
    if not n._draw_x then return false end
    local x, y, w, h = n._draw_x, n._draw_y, n._draw_w, n._draw_h
    if sx < x or sx >= x + w or sy < y or sy >= y + h then
        return false
    end
    local cx = x + w / 2
    local cy = y + h / 2
    local dx = sx - cx
    local dy = sy - cy
    -- No early return on (0, 0): pan_by_pixels is the only path that
    -- calls n.on_move, which is what clears state.follow_gps in the
    -- parent screen. Hitting the exact center pixel still needs to
    -- disable follow-mode.
    pan_by_pixels(n, dx, dy)
    return true
end

-- Pixel width of a label in its font, cached on the label table. Labels
-- are always measured and drawn at text step 0 (see the draw pass); the
-- cache key is theme.M, so a text-size switch just re-measures them.
local function label_width(lbl, font)
    if lbl._tw_key ~= theme.M then
        theme.set_font(font)
        lbl._tw = theme.text_width(lbl.text)
        lbl._lh = theme.font_height()
        lbl._tw_key = theme.M
    end
    return lbl._tw, lbl._lh
end

local function label_before(a, b)
    if a.type ~= b.type then return a.type < b.type end
    if a.lat ~= b.lat then return a.lat < b.lat end
    if a.lon ~= b.lon then return a.lon < b.lon end
    return a.text < b.text
end

-- Compute (or return the cached) label layout for the view whose
-- top-left is (origin_tile_x, origin_tile_y) at zoom z. The result is
-- an array of { text, font, water, wx, wy, tw, lh } in world pixels
-- (tile coordinate * TILE_SIZE), so it stays valid while panning
-- inside one LAYOUT_BUCKET. Labels are taken in importance order
-- (lower type first, then a deterministic tie-break so the cull
-- winner does not flicker), duplicates by text are dropped, and a
-- label is kept only if its box does not overlap an earlier one. The
-- overlap test only looks at the CULL_CELL grid cells the box covers.
label_layout = function(arc, z, origin_tile_x, origin_tile_y, w, h)
    local bx = math.floor(origin_tile_x * TILE_SIZE / LAYOUT_BUCKET)
    local by = math.floor(origin_tile_y * TILE_SIZE / LAYOUT_BUCKET)
    local c = arc._label_layout
    if c and c.z == z and c.bx == bx and c.by == by and c.w == w and c.h == h
            and c.metrics == theme.M then
        return c.items
    end

    -- Window in world px: the bucket's view plus a margin on each side.
    local wx0 = bx * LAYOUT_BUCKET - LAYOUT_MARGIN
    local wy0 = by * LAYOUT_BUCKET - LAYOUT_MARGIN
    local wx1 = wx0 + w + LAYOUT_BUCKET + 2 * LAYOUT_MARGIN
    local wy1 = wy0 + h + LAYOUT_BUCKET + 2 * LAYOUT_MARGIN
    local tl_lat, tl_lon = map_archive.tile_to_lat_lon(wx0 / TILE_SIZE, wy0 / TILE_SIZE, z)
    local br_lat, br_lon = map_archive.tile_to_lat_lon(wx1 / TILE_SIZE, wy1 / TILE_SIZE, z)
    local cand = arc:labels_in_bounds(z, math.min(tl_lat, br_lat), math.max(tl_lat, br_lat),
        math.min(tl_lon, br_lon), math.max(tl_lon, br_lon))
    table.sort(cand, label_before)

    -- The cap applies to labels inside the actual view at layout time
    -- plus the margin, scaled by area so panning keeps a similar density.
    local area_scale = ((wx1 - wx0) * (wy1 - wy0)) / (w * h)
    local cap = math.floor(MAX_LABELS * area_scale)

    local items, seen, grid = {}, {}, {}
    for i = 1, #cand do
        local lbl = cand[i]
        if not seen[lbl.text] then
            local font = LABEL_FONT[lbl.type] or DEFAULT_FONT
            local tw, lh = label_width(lbl, font)
            local px, py = map_archive.lat_lon_to_tile(lbl.lat, lbl.lon, z)
            -- Centered on the point so labels don't walk while panning.
            local lx = math.floor(px * TILE_SIZE - tw / 2)
            local ly = math.floor(py * TILE_SIZE - lh / 2)
            local gx0 = (lx - LABEL_GAP - wx0) // CULL_CELL
            local gy0 = (ly - LABEL_GAP - wy0) // CULL_CELL
            local gx1 = (lx + tw + LABEL_GAP - wx0) // CULL_CELL
            local gy1 = (ly + lh + LABEL_GAP - wy0) // CULL_CELL
            local overlaps = false
            for gy = gy0, gy1 do
                for gx = gx0, gx1 do
                    local cell = grid[gy * 4096 + gx]
                    if cell then
                        for k = 1, #cell do
                            local r = cell[k]
                            if not (lx + tw + LABEL_GAP < r.wx or lx > r.wx + r.tw + LABEL_GAP
                                    or ly + lh + LABEL_GAP < r.wy or ly > r.wy + r.lh + LABEL_GAP) then
                                overlaps = true
                                break
                            end
                        end
                    end
                    if overlaps then break end
                end
                if overlaps then break end
            end
            if not overlaps then
                local it = { text = lbl.text, font = font, water = (lbl.type == 5),
                             city = (lbl.type == 0),
                             wx = lx, wy = ly, tw = tw, lh = lh }
                items[#items + 1] = it
                seen[lbl.text] = true
                for gy = gy0, gy1 do
                    for gx = gx0, gx1 do
                        local key = gy * 4096 + gx
                        local cell = grid[key]
                        if not cell then cell = {}; grid[key] = cell end
                        cell[#cell + 1] = it
                    end
                end
                if #items >= cap then break end
            end
        end
    end
    theme.set_font("medium")
    arc._label_layout = { z = z, bx = bx, by = by, w = w, h = h,
                          metrics = theme.M, items = items, candidates = #cand }
    return items
end

-- Single source of truth for the bridge's tap slop. Required for the
-- on_touch_up tap-vs-drag decision below; reading it from touch_input
-- avoids two different thresholds drifting apart.
local TAP_SLOP = require("ezui.touch_input").TAP_SLOP or 12

node.register("map_view", {
    focusable = true,

    measure = function(n, max_w, max_h)
        return max_w, max_h
    end,

    -- Touch handling: the global bridge (lua/ezui/touch_input.lua)
    -- dispatches on_touch_down / on_touch_drag / on_touch_up to any
    -- node that registers them. We use that to convert a finger drag
    -- into a screen-pixel pan delta, the same primitive arrow-keys
    -- already feed into pan_by_pixels(). Tap-to-recenter is handled
    -- here in on_touch_up rather than via the touch/tap bus: the
    -- bridge cancels its own tap detection the moment a widget that
    -- owns the touch sees any move event (even a sub-slop jitter
    -- pixel from the capacitive panel), so touch/tap never fires
    -- once on_touch_down has been registered.
    on_touch_down = function(n, x, y)
        -- Stamp the down point so on_touch_drag can compute an
        -- incremental delta on every move event. (The bridge gives
        -- us absolute screen coords; we want frame-to-frame deltas.)
        n._touch_last_x = x
        n._touch_last_y = y
    end,

    on_touch_drag = function(n, x, y, _total_dx, _total_dy)
        local lx = n._touch_last_x or x
        local ly = n._touch_last_y or y
        local dx = x - lx
        local dy = y - ly
        n._touch_last_x = x
        n._touch_last_y = y
        if dx ~= 0 or dy ~= 0 then
            -- Drag content with the finger: when the user drags
            -- their finger right, the viewport should move left
            -- (the world under the finger stays put). pan_by_pixels
            -- pans the viewport, so the delta is negated.
            pan_by_pixels(n, -dx, -dy)
        end
    end,

    -- Two-finger gestures (routed here by the bridge once a second
    -- finger lands): the midpoint drags the map, the spread steps the
    -- zoom around the midpoint. With one finger left the map keeps
    -- panning under it; the bridge never turns any of this into a tap.
    on_touch_multi = function(n, pts)
        n._pinch = n._pinch or pinch.new()
        local dx, dy, steps, ax, ay = pinch.update(n._pinch, pts)
        if dx ~= 0 or dy ~= 0 then pan_by_pixels(n, -dx, -dy) end
        if steps ~= 0 and n._draw_x then
            zoom_around(n, steps,
                ax - (n._draw_x + n._draw_w / 2),
                ay - (n._draw_y + n._draw_h / 2))
        end
    end,

    on_touch_up = function(n, x, y, total_dx, total_dy)
        -- Tap = down + up within TAP_SLOP. A drag-pan already moved
        -- the viewport frame by frame in on_touch_drag, so anything
        -- past slop is a drag and the up is just the lift.
        if math.abs(total_dx or 0) <= TAP_SLOP and math.abs(total_dy or 0) <= TAP_SLOP then
            recenter_on_screen_point(n, x, y)
        end
    end,

    draw = function(n, d, x, y, w, h)
        local arc = n.archive
        if not arc then
            d.fill_rect(x, y, w, h, theme.color("SURFACE_ALT"))
            d.draw_text(x + 8, y + 8, "No map archive loaded", theme.color("TEXT_MUTED"))
            return
        end

        -- Cache the last-drawn bounds so external callers (the parent
        -- screen's touch/tap subscriber) can hit-test against the widget
        -- without knowing the layout. Refreshed every draw, so a layout
        -- change is reflected on the next frame.
        n._draw_x, n._draw_y, n._draw_w, n._draw_h = x, y, w, h

        d.set_clip_rect(x, y, w, h)

        -- Tile palette and label inks come from the active ezui theme. Tiles
        -- store semantic indices only — colors are decided here at draw time
        -- so a theme switch repaints without invalidating the tile cache.
        local map_style = theme.map_palette()
        local palette   = map_style.tiles

        -- Background wipe uses palette index 1 (land) so borders blend.
        d.fill_rect(x, y, w, h, palette[1])

        local z = n.zoom or arc.header.min_zoom
        local project, origin_tile_x, origin_tile_y = make_projector(n, x, y, w, h)

        -- Visible tile range. We nudge outward by 1 tile to cover partial tiles
        -- at the edges without extra arithmetic.
        local start_tx = math.floor(origin_tile_x)
        local start_ty = math.floor(origin_tile_y)
        local tiles_x = math.ceil(w / TILE_SIZE) + 1
        local tiles_y = math.ceil(h / TILE_SIZE) + 1
        local max_tile = (1 << z) - 1

        for ty = 0, tiles_y - 1 do
            for tx = 0, tiles_x - 1 do
                local tile_x = start_tx + tx
                local tile_y = start_ty + ty
                if tile_x >= 0 and tile_x <= max_tile and tile_y >= 0 and tile_y <= max_tile then
                    local screen_x = x + math.floor((tile_x - origin_tile_x) * TILE_SIZE)
                    local screen_y = y + math.floor((tile_y - origin_tile_y) * TILE_SIZE)

                    local data = arc:get_tile(z, tile_x, tile_y)
                    if type(data) == "string" and data ~= "pending" then
                        d.draw_indexed_bitmap(screen_x, screen_y, TILE_SIZE, TILE_SIZE, data, palette)
                    else
                        -- Pending or missing: try a cached ancestor as a blurry
                        -- placeholder so the user sees movement. The archive's
                        -- on_tile_loaded hook will invalidate the screen when
                        -- the real tile lands in cache.
                        local parent_data, sx, sy, sw, sh = arc:get_parent_fallback(z, tile_x, tile_y)
                        if parent_data then
                            d.draw_indexed_bitmap_scaled(
                                screen_x, screen_y, TILE_SIZE, TILE_SIZE,
                                parent_data, palette, sx, sy, sw, sh)
                        end
                    end
                end
            end
        end

        -- Label overlay. The layout (which labels win the collision cull
        -- and where they sit, in world pixels) is cached on the archive
        -- and only recomputed after a zoom change, a text-size change,
        -- or a pan of LAYOUT_BUCKET px; a normal frame just draws it.
        if n.show_labels ~= false then
            -- Place names keep the Normal font size under Large text: the
            -- cull layout is tuned for those widths, and larger names
            -- would hide most of the map. Only the chrome scales.
            local text_step = ez.display.get_text_step and ez.display.get_text_step() or 0
            if text_step ~= 0 then ez.display.set_text_step(0) end
            local layout = label_layout(arc, z, origin_tile_x, origin_tile_y, w, h)
            local label_halo  = map_style.label_halo
            local label_water = map_style.label_water
            local label_ink   = map_style.label_ink
            local bold_cities = map_style.label_bold_cities
            local ox = origin_tile_x * TILE_SIZE - x
            local oy = origin_tile_y * TILE_SIZE - y
            local cur_font = nil
            local drawn = 0
            -- Screen rects of the names drawn this frame, handed to
            -- overlays so peer names can skip spots a place name holds.
            local rects = {}
            n._label_rects = rects
            for i = 1, #layout do
                local it = layout[i]
                local lx = math.floor(it.wx - ox)
                local ly = math.floor(it.wy - oy)
                if lx + it.tw > x and lx < x + w and ly + it.lh > y and ly < y + h then
                    if it.font ~= cur_font then
                        theme.set_font(it.font)
                        cur_font = it.font
                    end
                    local text = it.text
                    local ink = it.water and label_water or label_ink
                    for k = 1, HALO_COUNT do
                        local o = HALO_OFFSETS[k]
                        d.draw_text(lx + o[1], ly + o[2], text, label_halo)
                    end
                    if bold_cities and it.city then
                        -- Ark Pixel has 1 px strokes; dark ink inside a
                        -- light halo reads as outlined letters. Draw it
                        -- twice 1 px apart (with the halo extended to match)
                        -- for solid 2 px strokes.
                        d.draw_text(lx + 2, ly, text, label_halo)
                        d.draw_text(lx + 1, ly - 1, text, label_halo)
                        d.draw_text(lx + 1, ly + 1, text, label_halo)
                        d.draw_text(lx + 1, ly, text, ink)
                    end
                    d.draw_text(lx, ly, text, ink)
                    drawn = drawn + 1
                    rects[#rects + 1] = { lx, ly, it.tw, it.lh }
                end
            end
            n._labels_drawn = drawn
            -- Restore medium font so the surrounding UI doesn't inherit ours.
            if text_step ~= 0 then ez.display.set_text_step(text_step) end
            if cur_font then theme.set_font("medium") end
        end

        -- Overlay hook: GPS dot, pins, route lines. Runs after tiles/labels so
        -- the caller paints on top, and receives the same projection function.
        if n.overlay_fn then
            n.overlay_fn(d, x, y, w, h, project, n.show_labels ~= false and n._label_rects or nil)
        end

        -- Center crosshair so the user knows what zoom is anchored on.
        -- Suppressed when follow_gps is on (the GPS dot already marks the spot).
        if n.show_crosshair ~= false then
            local cx = x + math.floor(w / 2)
            local cy = y + math.floor(h / 2)
            local ink  = map_style.label_ink
            local halo = map_style.label_halo
            d.fill_rect(cx - 4, cy, 9, 1, ink)
            d.fill_rect(cx, cy - 4, 1, 9, ink)
            -- Two-pixel highlights at each tip so the crosshair stays legible
            -- whether the underlying tile is land, water, or a road.
            d.fill_rect(cx - 4, cy - 1, 1, 3, halo)
            d.fill_rect(cx + 4, cy - 1, 1, 3, halo)
            d.fill_rect(cx - 1, cy - 4, 3, 1, halo)
            d.fill_rect(cx - 1, cy + 4, 3, 1, halo)
        end

        -- Focus indicator: thin rectangle around the widget when focused.
        if n._focused then
            d.draw_rect(x, y, w, h, theme.color("ACCENT"))
        end

        d.set_clip_rect(0, 0, theme.SCREEN_W, theme.SCREEN_H)
    end,

    on_key = function(n, key)
        local arc = n.archive
        if not arc then return nil end

        local s = key.special
        if s == "UP"    then pan_by_pixels(n, 0, -PAN_STEP_PIXELS); return "handled" end
        if s == "DOWN"  then pan_by_pixels(n, 0,  PAN_STEP_PIXELS); return "handled" end
        if s == "LEFT"  then pan_by_pixels(n, -PAN_STEP_PIXELS, 0); return "handled" end
        if s == "RIGHT" then pan_by_pixels(n,  PAN_STEP_PIXELS, 0); return "handled" end

        local ch = key.character
        if ch == "+" or ch == "=" or s == "PAGE_UP"   then set_zoom(n, (n.zoom or 0) + 1); return "handled" end
        if ch == "-" or ch == "_" or s == "PAGE_DOWN" then set_zoom(n, (n.zoom or 0) - 1); return "handled" end
        if ch == "l" or ch == "L" then
            n.show_labels = not (n.show_labels ~= false)
            return "handled"
        end
        return nil
    end,
})

-- Convenience constructor for screens that prefer function-style composition.
--- Construct a map node; props contains archive, center and zoom settings.
--- @function map_view(props)
--- @return Map node (the supplied props table)
local function map_view(props)
    props.type = "map_view"
    return props
end

return {
    map_view = map_view,
    zoom_around = zoom_around,
    label_layout = label_layout,
    recenter_on_screen_point = recenter_on_screen_point,
}
