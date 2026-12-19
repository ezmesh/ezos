-- Desktop home screen
-- Wallpaper plus either the "new" clock/mesh/dock layout or the
-- "classic" 48px icon row, selected by the desk_style pref.

local theme   = require("ezui.theme")
local node    = require("ezui.node")
local focus   = require("ezui.focus")
local text    = require("ezui.text")
local icons   = require("ezui.icons")
local shadows = require("ezui.shadows")
local dl      = require("ezui.dl")

-- transparent_status: the desktop draws the wallpaper edge-to-edge, so
-- let the global status bar blend into it via a dithered background
-- instead of the opaque black strip used elsewhere.
local Desktop = { title = "Desktop", transparent_status = true }

-- Screen geometry
local W, H = 320, 240
local ICON_SIZE = 48       -- Native 48px icons (no scaling)
local COLS = 4
local ICON_GAP_X = 16

-- Available wallpaper files (on LittleFS at /fs/wallpapers/NAME.jpg)
local wallpaper_names = {
    "astronaut", "autumn-tree", "ocean-sunset",
    "green-coastline", "underwater",
}
-- Wallpaper draw path:
--   wallpaper_raw  — 320×240 RGB565 blob in LGFX byte-order, blitted via
--                    d.draw_bitmap (~3 ms per frame). Preferred.
--   wallpaper_data — JPEG bytes, decoded via d.draw_jpeg (~55 ms per
--                    frame). Fallback, only hit on a cache miss.
-- The raw blob is generated on first load by decoding the JPEG into an
-- off-screen sprite and copying its pixel buffer out, then cached under
-- /fs/cache/wallpapers/<name>.rgb565 so subsequent boots skip the
-- decode entirely.
local CACHE_DIR = "/fs/cache/wallpapers"
local wallpaper_raw = nil
local wallpaper_data = nil
-- Format of `wallpaper_data` for the fallback decode path: "jpeg" or
-- "png". Only consulted when sprite alloc failed and we couldn't
-- pre-decode into `wallpaper_raw`, so it stays nil on the happy path.
local wallpaper_data_format = nil
local wallpaper_index = 1

-- Stub kept so on_enter can call it without hauling around the old
-- pan/tile prefs that were removed when the wallpaper-pan feature
-- went away. If we ever bring back animated wallpapers this is the
-- function that should re-fetch their prefs from NVS.
local function refresh_wallpaper_prefs() end

local function cache_path_for(name_or_path)
    -- Strip directory + extension to get a stable cache key.
    local stem = name_or_path:match("([^/]+)%.[^/]+$") or name_or_path
    return CACHE_DIR .. "/" .. stem .. ".rgb565"
end

-- Format detection from the first few bytes. Cheap enough to do on
-- every load, and avoids forcing callers to thread a format hint.
local function detect_image_format(bytes)
    if not bytes or #bytes < 8 then return nil end
    if bytes:byte(1) == 0xFF and bytes:byte(2) == 0xD8 then
        return "jpeg"
    end
    if bytes:byte(1) == 0x89 and bytes:byte(2) == 0x50
        and bytes:byte(3) == 0x4E and bytes:byte(4) == 0x47 then
        return "png"
    end
    return nil
end

local function decode_image_to_raw(image_bytes, fmt)
    local sp = ez.display.create_sprite(theme.SCREEN_W, theme.SCREEN_H)
    if not sp then return nil end
    local ok
    if fmt == "png" then
        ok = sp:draw_png(0, 0, image_bytes)
    else
        ok = sp:draw_jpeg(0, 0, image_bytes)
    end
    if not ok then sp:destroy(); return nil end
    local raw = sp:get_raw()
    sp:destroy()
    return raw
end

local gradient_bands = nil

-- Pulse highlight: a single cached white round-rect sprite that gets
-- pushed on top of the plate with variable alpha. The display supports
-- true per-pixel alpha blending on sprites (see display.create_sprite),
-- so this is real opacity — not a dither approximation.
local pulse_sprite = nil
local pulse_sprite_key = nil  -- "<pw>x<radius>" so we rebuild on geometry change
local TRANSPARENT_MAGENTA = 0xF81F

local function ensure_pulse_sprite(pw, radius)
    local key = pw .. "x" .. radius
    if pulse_sprite and pulse_sprite_key == key then return pulse_sprite end
    if pulse_sprite and pulse_sprite.destroy then
        pulse_sprite:destroy()
    end
    local size = pw + 4  -- +2px halo margin on each side
    local s = ez.display.create_sprite(size, size)
    if not s then return nil end
    s:set_transparent_color(TRANSPARENT_MAGENTA)
    s:clear(TRANSPARENT_MAGENTA)
    s:fill_round_rect(2, 2, pw, pw, radius, ez.display.rgb(255, 255, 255))
    pulse_sprite = s
    pulse_sprite_key = key
    return s
end

local function build_gradient()
    if gradient_bands then return end
    gradient_bands = {}
    local band_h = 4
    local bands = math.ceil(H / band_h)
    for i = 0, bands - 1 do
        local t = i / (bands - 1)
        local v = math.floor(40 * (1 - t) + 8 * t)
        gradient_bands[i + 1] = {
            y = i * band_h,
            h = band_h,
            color = ez.display.rgb(v, v, v + 5),
        }
    end
end

local function finish_load(image_path, cache_path, image_bytes)
    -- Cache miss: decode the JPEG/PNG into a sprite, save the raw
    -- buffer for next time, then switch the draw path to the raw
    -- blit. Both formats produce the same RGB565 output so the cache
    -- is format-agnostic.
    local fmt = detect_image_format(image_bytes) or "jpeg"
    local raw = decode_image_to_raw(image_bytes, fmt)
    if raw then
        wallpaper_raw = raw
        wallpaper_data = nil
        wallpaper_data_format = nil
        -- write_file requires the parent directory to exist. mkdir is
        -- idempotent so it's safe to call on every miss.
        ez.storage.mkdir("/fs/cache")
        ez.storage.mkdir(CACHE_DIR)
        ez.storage.write_file(cache_path, raw)
        ez.log("[Desktop] Cached " .. cache_path .. " (" .. #raw .. " bytes)")
    else
        -- Sprite alloc or decode failed -- fall back to per-frame
        -- decode. Stash the format alongside the bytes so the draw
        -- path picks the right decoder.
        wallpaper_raw = nil
        wallpaper_data = image_bytes
        wallpaper_data_format = fmt
        ez.log("[Desktop] Raw cache unavailable, using " .. fmt .. " decode path")
    end
    local screen_mod = require("ezui.screen")
    screen_mod.invalidate()
end

local function load_from(image_path)
    -- Stamp the pending pref *before* the async read starts. If the
    -- decoder or sprite allocator crashes the device (native code,
    -- so pcall can't catch it), the next boot sees this stamp and
    -- reverts the wallpaper to the first built-in -- otherwise we'd
    -- crash on the same file every boot and the desktop would look
    -- like a bootloop.
    ez.storage.set_pref("wp_load_pending", image_path)

    local async = require("ezui.async")
    async.task(function()
        local cache_path = cache_path_for(image_path)

        -- Fast path: use the cached raw blob if its size matches the
        -- panel. A short/corrupt file falls through to the decode path.
        local cached = async_read(cache_path)
        if cached and #cached == theme.SCREEN_W * theme.SCREEN_H * 2 then
            wallpaper_raw = cached
            wallpaper_data = nil
            wallpaper_data_format = nil
            ez.log("[Desktop] Raw wallpaper hit: " .. cache_path .. " (" .. #cached .. " bytes)")
            ez.storage.set_pref("wp_load_pending", "")
            local screen_mod = require("ezui.screen")
            screen_mod.invalidate()
            return
        end

        -- Slow path: decode the source once, cache the raw output.
        local data = async_read(image_path)
        if data and #data > 0 then
            finish_load(image_path, cache_path, data)
        else
            ez.log("[Desktop] Wallpaper not found: " .. image_path)
        end
        -- Clear the pending stamp once control returns here — either the
        -- raw cache was written successfully, or the decode silently fell
        -- back to the per-frame JPEG path. In both cases the process
        -- survived, so the stamp no longer means "last load crashed".
        ez.storage.set_pref("wp_load_pending", "")
    end)
end

-- Look up a wallpaper by stem name. Built-in wallpapers ship as
-- JPEGs, but the user can drop a same-named PNG into /fs/wallpapers
-- (or save a paint canvas there) to override; PNG wins when both
-- exist because it's the format the user explicitly chose.
local function load_wallpaper(name)
    local png_path = "/fs/wallpapers/" .. name .. ".png"
    if ez.storage.exists and ez.storage.exists(png_path) then
        load_from(png_path)
        return
    end
    load_from("/fs/wallpapers/" .. name .. ".jpg")
end

-- Load wallpaper from an arbitrary file path (set by file manager)
local function load_wallpaper_path(full_path)
    load_from(full_path)
end

-- Icon definitions: 4 desktop shortcuts
local icon_defs = {
    { label = "Messages", icon = icons.mail,    screen = "$screens/chat/messages.lua",
      solid = "messages20", unread = true },
    { label = "Contacts", icon = icons.users,   mod = "screens.chat.contacts",
      solid = "contacts20" },
    { label = "Map",      icon = icons.globe,   mod = "screens.tools.map_loader",
      solid = "pin20" },
    { label = "More",     icon = icons.more_horiz, screen = "$screens/menu.lua",
      new_label = "Menu", solid = "grid" },
}

-- Register desktop-specific node types

-- Animated contour wallpaper (pref wall_anim, new style only). Cached
-- here and refreshed in on_enter so draw() doesn't hit NVS every frame.
-- Contour wallpaper frame rate. The lines drift slowly, so a few frames a
-- second looks nearly as smooth as 12 fps at a fraction of the CPU cost.
-- Pref `wall_fps` (1..12), default 4.
-- Contour clock. The field moves by the elapsed time between frames, so at
-- a low frame rate each frame would jump further. Slow the clock in
-- proportion (12 fps is the design's reference frame rate) so every frame moves
-- the same small step; the drift is slower but stays smooth. The clock is
-- anchored at the first Desktop frame so it continues from the boot splash.
local contour_anchor = nil
local function contour_time()
    local now = ez.system.millis()
    local fps = tonumber(ez.storage.get_pref("wall_fps", "4")) or 4
    if not contour_anchor then contour_anchor = now end
    -- A further 4x slower than the design's reference speed: a calm drift
    -- reads better as a wallpaper and keeps each step tiny.
    return math.floor(contour_anchor + (now - contour_anchor) * math.min(fps, 12) / 48)
end

local function anim_ms()
    local fps = tonumber(ez.storage.get_pref("wall_fps", "4")) or 4
    if fps < 1 then fps = 1 elseif fps > 12 then fps = 12 end
    return math.floor(1000 / fps)
end
local anim_on = false
local anim_timer = nil

local function anim_wanted()
    return ez.display.draw_contours ~= nil
        and ez.storage.get_pref("wall_anim", "1") ~= "0"
end

node.register("wallpaper", {
    measure = function(n, max_w, max_h)
        return max_w, max_h
    end,
    draw = function(n, d, x, y, w, h)
        -- Wallpapers are authored at the full 320x240 panel size. The
        -- desktop sits under the global status bar, so the zstack would
        -- otherwise allocate the reduced content area and clip the image.
        -- Draw edge-to-edge; the opaque status bar covers the top strip.
        -- The contour field replaces both the image and the dark band
        -- behind the dock (its "desk" row floor dims the dock rows).
        if n.plain and anim_on then
            d.draw_contours("desk", contour_time())
            return
        end
        if wallpaper_raw then
            d.draw_bitmap(0, 0, theme.SCREEN_W, theme.SCREEN_H, wallpaper_raw)
        elseif wallpaper_data then
            if wallpaper_data_format == "png" then
                d.draw_png(0, 0, wallpaper_data)
            else
                d.draw_jpeg(0, 0, wallpaper_data)
            end
        else
            build_gradient()
            for _, band in ipairs(gradient_bands) do
                d.fill_rect(0, band.y, theme.SCREEN_W, band.h, band.color)
            end
        end

        -- The "new" style puts its own dark backings behind text, so it
        -- skips the fades and only keeps the shadow under the status bar.
        if n.plain then
            shadows.draw_horizontal(d, shadows.top, 0, 0, theme.SCREEN_W)
            return
        end

        -- Soft fade over the bottom strip where the icon labels sit so
        -- bright wallpapers don't wash out the text.
        local fade_h = shadows.STRIP_SHORT
        shadows.draw_horizontal(d, shadows.bottom,
            0, theme.SCREEN_H - fade_h, theme.SCREEN_W)

        -- Matching top shadow that sits under the translucent status bar.
        -- Drawn here (inside the wallpaper node) so it paints before the
        -- global status bar renders over it — darkens the wallpaper
        -- behind the bar so the node ID / clock stay legible without
        -- making the bar itself fully opaque.
        shadows.draw_horizontal(d, shadows.top, 0, 0, theme.SCREEN_W)
    end,
})

node.register("desktop_icon", {
    focusable = true,

    measure = function(n, max_w, max_h)
        local slot_w = math.floor((W - ICON_GAP_X * (COLS + 1)) / COLS)
        theme.set_font("medium_aa")
        local label_h = theme.font_height()
        return slot_w, ICON_SIZE + label_h + 4
    end,

    draw = function(n, d, x, y, w, h)
        local focused = n._focused
        local cx = x + math.floor(w / 2)

        theme.set_font("medium_aa")
        local label = n.label or ""
        local lw = theme.text_width(label)

        -- Render the icon as layers (bottom to top):
        --   0. Glowing accent border when focused (concentric round rects).
        --   1. Rounded-rect plate in the icon's accent colour.
        --   2. White glyph PNG centred on the plate.
        --   3. Shared glass shim (gradient + highlight + border).
        local png = n.icon and n.icon.lg
        if png then
            local icon_w = 48
            local ix = cx - math.floor(icon_w / 2)
            local iy = y + 2

            local inset  = icons._plate_inset or 4
            local radius = icons._plate_radius or 8
            local pw     = icons._plate_size or (icon_w - 2 * inset)
            local color  = n.icon.color or ez.display.rgb(80, 80, 90)

            -- Pulsing phase for the focused icon. Period ~1.4 s.
            local phase = 0
            if focused then
                local t = ez.system.millis() / 1000.0
                phase = math.sin(t * 2 * math.pi / 1.4)
                local screen_mod = require("ezui.screen")
                screen_mod.invalidate()
            end

            -- Plate
            d.fill_round_rect(ix + inset - 1, iy + inset - 1,
                              pw + 2, pw + 2, radius + 1, color)

            -- Pulse highlight: a cached white round-rect sprite pushed
            -- on top of the plate with variable alpha so the focused
            -- icon breathes.
            if focused then
                local pulse_hi = (phase + 1) / 2  -- remap -1..+1 to 0..1
                local hi = ensure_pulse_sprite(pw, radius)
                if hi then
                    local alpha = math.floor(40 + 80 * pulse_hi)
                    hi:push(ix + inset - 2, iy + inset - 2, alpha)
                end
            end

            d.draw_png(ix, iy, png)

            if icons._shim then
                d.draw_png(ix, iy, icons._shim)
            end
        end

        -- Label: bold when focused, regular otherwise. 1px black shadow
        -- for legibility over bright wallpapers.
        if focused then
            theme.set_font("medium_aa", "bold")
            lw = theme.text_width(label)
        end
        local lx = cx - math.floor(lw / 2)
        local ly = y + ICON_SIZE + 3
        d.draw_text(lx + 1, ly + 1, label, ez.display.rgb(0, 0, 0))
        d.draw_text(lx, ly, label, ez.display.rgb(230, 230, 235))
        if focused then
            theme.set_font("medium_aa")
        end
    end,

    on_activate = function(n, key)
        local ok, ui_sounds = pcall(require, "services.ui_sounds")
        if ok then ui_sounds.play("button") end
        if n.on_press then n.on_press() end
        return "handled"
    end,

    on_key = function(n, key)
        if key.special == "LEFT" then
            focus.prev()
            return "handled"
        elseif key.special == "RIGHT" then
            focus.next()
            return "handled"
        end
        if key.special == "UP" or key.special == "DOWN" then
            return "handled"
        end
        return nil
    end,
})

-- ---------------------------------------------------------------------------
-- "new" desktop style (pref desk_style): big clock, mesh summary pill,
-- 38px dock tiles and a hint bar. The "classic" style keeps the 48px
-- glass icons above. Both share the wallpaper node, the icon list and
-- the key/touch behaviour.
-- ---------------------------------------------------------------------------

local function desk_style()
    local v = ez.storage.get_pref("desk_style", "new")
    if v == "classic" then return "classic" end
    return "new"
end


local DOW = { "SUN", "MON", "TUE", "WED", "THU", "FRI", "SAT" }
local MON = { "JAN", "FEB", "MAR", "APR", "MAY", "JUN",
              "JUL", "AUG", "SEP", "OCT", "NOV", "DEC" }

-- Day of week (1 = Sunday) by Sakamoto's method; ez.system.get_time()
-- does not report a weekday.
local function day_of_week(y, m, d)
    local t = { 0, 3, 2, 5, 0, 3, 5, 1, 4, 6, 2, 4 }
    if m < 3 then y = y - 1 end
    return (y + y // 4 - y // 100 + y // 400 + t[m] + d) % 7 + 1
end

-- Keep only printable ASCII: node names come from NVS / peers and the
-- bitmap fonts render anything else as a missing-glyph box.
local function ascii(s)
    return (tostring(s or ""):gsub("[^\32-\126]", "?"))
end

-- Snapshot of everything the new style displays. Polled at most every
-- POLL_MS from draw() and from the on_enter interval so a full frame
-- never hits get_nodes() more than once.
local POLL_MS = 3000
local info = nil
local info_at = -POLL_MS

local function rssi_bars(rssi)
    if not rssi or rssi == 0 then return 0 end
    if rssi > -80 then return 3 end
    if rssi > -100 then return 2 end
    return 1
end

local function compute_info()
    local r = {}
    local radio_ok = ez.mesh and ez.mesh.is_initialized
        and ez.mesh.is_initialized() or false
    r.radio_ok = radio_ok

    local name = (radio_ok and ez.mesh.get_node_name) and ez.mesh.get_node_name() or nil
    if not name or name == "" then
        name = (radio_ok and ez.mesh.get_short_id) and ez.mesh.get_short_id() or nil
    end
    name = name and ascii(name) or nil
    if name and #name > 16 then name = name:sub(1, 15) .. "." end
    r.name = name

    r.count = 0
    if radio_ok and ez.mesh.get_node_count then
        r.count = ez.mesh.get_node_count() or 0
    end
    -- Hops and RSSI come from the most recently heard node: that is the
    -- freshest description of our link to the mesh.
    if radio_ok and r.count > 0 and ez.mesh.get_nodes then
        local best
        for _, n in ipairs(ez.mesh.get_nodes() or {}) do
            if n.age_seconds and (not best or n.age_seconds < best.age_seconds) then
                best = n
            end
        end
        if best then
            r.hops = best.hops
            if best.rssi and best.rssi ~= 0 then r.rssi = best.rssi end
        end
    end
    r.bars = radio_ok and rssi_bars(r.rssi) or nil

    r.unread = 0
    local ok, dm = pcall(require, "services.direct_messages")
    if ok and dm and dm.get_total_unread then
        r.unread = dm.get_total_unread() or 0
    end

    local t = ez.system.get_time and ez.system.get_time() or nil
    if t and t.hour and t.year and t.year >= 2020 then
        local mm = t.min or t.minute or 0
        if ez.storage.get_pref("time_format", "24h") == "12h" then
            local h = t.hour % 12
            if h == 0 then h = 12 end
            r.clock = string.format("%d:%02d", h, mm)
            r.ampm = t.hour < 12 and "AM" or "PM"
        else
            r.clock = string.format("%02d:%02d", t.hour, mm)
        end
        local dow = DOW[day_of_week(t.year, t.month, t.day)] or ""
        r.date = string.format("%s %d %s", dow, t.day, MON[t.month] or "")
        if r.ampm then r.date = r.date .. "  " .. r.ampm end
    else
        r.clock = "--:--"
        r.date = "CLOCK NOT SET"
    end
    return r
end

local function info_key(r)
    return table.concat({ r.name or "", r.count, r.hops or "", r.rssi or "",
        r.unread, r.clock, r.date }, "|")
end

local function get_info(force)
    local now = ez.system.millis()
    if force or not info or now - info_at >= POLL_MS then
        info = compute_info()
        info_at = now
    end
    return info
end

-- Big clock, date line and mesh pill (Solid-Desktop board). Coordinates
-- are relative to the content area under the 20 px top bar; the body is
-- inset 12 px with 10 px top padding.
node.register("desk_info", {
    measure = function(n, max_w, max_h)
        return max_w, 106
    end,
    draw = function(n, d, x, y, w, h)
        local r = get_info()
        local lx = x + 12

        -- Clock: Spleen 16x32.
        dl.font("clock")
        local cy = y + 10
        d.draw_text(lx, cy, r.clock, dl.c("TEXT"))

        -- Date line: Cozette in the accent on an ink backing so it reads
        -- over any wallpaper.
        dl.font("mono")
        local dy = cy + 32 + 6
        d.fill_rect(lx - 3, dy - 1, #r.date * 6 + 6, 15, dl.c("INK"))
        d.draw_text(lx, dy, r.date, dl.c("MINT"))

        -- Mesh pill: 26 px, surface 1 with a 1 px line ring, radius 6.
        -- "3 nodes" in Next 13, then "1 hop . -26 dBm" in Cozette. The
        -- hop/dBm detail is hidden when the newest node has no live RSSI.
        local py = dy + 14 + 10
        local ph = 26
        local count_s = r.radio_ok
            and (r.count .. (r.count == 1 and " node" or " nodes"))
            or "radio off"
        local detail
        if r.radio_ok and r.rssi then
            local seg = {}
            if r.hops then
                seg[#seg + 1] = r.hops .. (r.hops == 1 and " hop" or " hops")
            end
            seg[#seg + 1] = string.format("\u{2212}%d dBm", math.abs(r.rssi))
            if r.rssi > 0 then seg[#seg] = r.rssi .. " dBm" end
            detail = table.concat(seg, " \u{00B7} ")
        end
        dl.font("body")
        local count_w = theme.text_width(count_s)
        local detail_w = 0
        if detail then
            detail_w = (utf8 and utf8.len(detail) or #detail) * 6
        end
        local pw = 8 + 6 + 6 + count_w + (detail and (6 + detail_w) or 0) + 8
        local px = lx - 3
        d.fill_round_rect(px, py, pw, ph, 6, dl.c("S1"))
        d.draw_round_rect(px, py, pw, ph, 6, dl.c("LINE"))
        local ix = px + 8
        local mid = py + ph // 2
        if r.radio_ok then
            dl.mesh_mark(d, ix, mid - 3)
        else
            d.fill_rect(ix, mid - 3, 6, 6, dl.c("MUTED"))
        end
        ix = ix + 12
        dl.font("body")
        d.draw_text(ix, mid - theme.font_height() // 2, count_s, dl.c("TEXT"))
        ix = ix + count_w + 6
        if detail then
            dl.font("mono")
            d.draw_text(ix, mid - 7, detail, dl.c("MUTED"))
        end
    end,
})

local TILE = 40        -- dock tile edge (px)
local TILE_SLOT = 60   -- slot width incl. label
local TILE_R = 8       -- tile radius

-- Dock tile: 40 x 40, radius 8, 20 px solid icon. Resting: surface 1 with
-- a 1 px line ring and an accent icon. Focused: accent fill and an
-- accent-ink icon (tiles change fill only, no ring). Label below in
-- Next 11, Medium/muted at rest, Bold/text when focused. Messages shows
-- the unread counter on its top-right corner with a 2 px ink cut-out.
node.register("desk_tile", {
    focusable = true,

    measure = function(n, max_w, max_h)
        return TILE_SLOT, TILE + 2 + 14
    end,

    draw = function(n, d, x, y, w, h)
        local focused = n._focused
        local tx = x + (w - TILE) // 2
        local ty = y
        local mint = dl.c("MINT")
        local fill = focused and mint or dl.c("S1")
        d.fill_round_rect(tx, ty, TILE, TILE, TILE_R, fill)
        if not focused then
            d.draw_round_rect(tx, ty, TILE, TILE, TILE_R, dl.c("LINE"))
        end
        if n.solid then
            dl.icon(d, n.solid, tx + 10, ty + 10,
                focused and dl.c("MINT_INK") or mint, fill)
        end

        local unread = n.badge and n.badge() or 0
        if unread > 0 then
            local cw = dl.counter_width(unread)
            dl.counter(d, tx + TILE - cw + 4, ty - 5, unread,
                { cutout = dl.c("INK") })
        end

        dl.font(focused and "sec_b" or "sec")
        local label = n.label or ""
        local lw = theme.text_width(label)
        local lx = x + (w - lw) // 2
        local ly = ty + TILE + 2 + (14 - theme.font_height()) // 2
        d.draw_text(lx + 1, ly + 1, label, dl.c("INK"))
        d.draw_text(lx, ly, label, focused and dl.c("TEXT") or dl.c("MUTED"))
    end,

    on_activate = function(n, key)
        local ok, ui_sounds = pcall(require, "services.ui_sounds")
        if ok then ui_sounds.play("button") end
        if n.on_press then n.on_press() end
        return "handled"
    end,

    on_key = function(n, key)
        if key.special == "LEFT" then
            focus.prev()
            return "handled"
        elseif key.special == "RIGHT" then
            focus.next()
            return "handled"
        end
        if key.special == "UP" or key.special == "DOWN" then
            return "handled"
        end
        return nil
    end,
})

-- Key hints. The device has no Tab key; the desktop opens the menu on
-- a bare "m" press (see Desktop:handle_key), so the hint names M.
local HINTS = {
    { "enter", "open" },
    { "lr",    "move" },
    { "M",     "menu" },
}


-- ---------------------------------------------------------------------------
-- Desktop screen definition
-- ---------------------------------------------------------------------------

function Desktop:build(state)
    local style = desk_style()
    local row_icons = {}
    for _, def in ipairs(icon_defs) do
        row_icons[#row_icons + 1] = {
            type = style == "new" and "desk_tile" or "desktop_icon",
            label = (style == "new" and def.new_label) or def.label,
            icon = def.icon,
            solid = def.solid,
            badge = def.unread and function() return get_info().unread or 0 end or nil,
            on_press = function()
                ez.log("[Desktop] " .. def.label)
                if def.mod then
                    local screen_mod = require("ezui.screen")
                    local ScreenDef = require(def.mod)
                    local inst = screen_mod.create(ScreenDef, {})
                    screen_mod.push(inst)
                elseif def.screen then
                    local ui = require("ezui")
                    ui.push_screen(def.screen)
                end
            end,
        }
    end

    -- The new style draws its own 20 px top bar, so it runs fullscreen
    -- and the global status bar (with its centred title) stays hidden.
    Desktop.fullscreen = (style == "new")
    if style == "new" then
        -- Four 60 px slots spread across 288 px (body inset 12 + dock
        -- padding 4 on each side).
        local gap = (W - 32 - COLS * TILE_SLOT) // (COLS - 1)
        local r = get_info()
        return {
            type = "zstack",
            children = {
                { type = "wallpaper", plain = true },
                {
                    type = "vbox", gap = 0, children = {
                        { type = "dl_top_bar", label = r.name, no_line = true,
                          mesh_count = r.radio_ok and r.count or nil },
                        { type = "desk_info" },
                        { type = "spacer", grow = 1 },
                        {
                            type = "hbox",
                            gap = gap,
                            padding = { 0, 16, 0, 16 },
                            children = row_icons,
                        },
                        { type = "spacer", h = 6, grow = 0 },
                        { type = "dl_hint_bar", hints = HINTS },
                    },
                },
            },
        }
    end

    return {
        type = "zstack",
        children = {
            { type = "wallpaper" },

            -- Icons anchored near the bottom of the wallpaper, with the
            -- global status bar taking the top strip.
            {
                type = "vbox", gap = 0, children = {
                    { type = "spacer", grow = 1 },
                    {
                        type = "hbox",
                        gap = ICON_GAP_X,
                        padding = { 0, ICON_GAP_X, 0, ICON_GAP_X },
                        children = row_icons,
                    },
                    { type = "spacer", h = 12, grow = 0 },
                },
            },
        },
    }
end

-- Flips true after the first rotate-on-boot has fired this session, so
-- subsequent Desktop:on_enter calls within the same boot don't cycle
-- the wallpaper repeatedly when the user is in "boot" rotate mode.
local rotated_this_boot = false

-- Cycle forward through the built-in name list. If the active
-- wallpaper is a custom path (not in the list) we fall back to the
-- first named entry.
-- Scan the wallpaper directory for all available images (built-in +
-- user-added). Falls back to the hardcoded list if the dir is missing.
local function list_wallpapers()
    local files = ez.storage.list_dir("/fs/wallpapers") or {}
    local names = {}
    for _, f in ipairs(files) do
        local fname = type(f) == "table" and f.name or f
        if type(fname) == "string" then
            local stem = fname:match("^(.+)%.jpe?g$") or fname:match("^(.+)%.png$")
            if stem then names[#names + 1] = stem end
        end
    end
    if #names == 0 then return wallpaper_names end
    table.sort(names)
    return names
end

local function advance_wallpaper_name()
    local all = list_wallpapers()
    if #all == 0 then return wallpaper_names[1] end
    local pick = all[math.random(1, #all)]
    ez.storage.set_pref("wallpaper", pick)
    ez.storage.set_pref("wallpaper_path", "")
    for i, name in ipairs(wallpaper_names) do
        if name == pick then wallpaper_index = i break end
    end
    return pick
end

-- The new style shows data the global status poll doesn't track (node
-- count, RSSI, unread). Re-poll on an interval and redraw only when
-- something visible changed.
local refresh_timer = nil

local function stop_refresh()
    if refresh_timer then
        ez.system.cancel_timer(refresh_timer)
        refresh_timer = nil
    end
end

local function start_refresh()
    stop_refresh()
    if desk_style() ~= "new" or not ez.system.set_interval then return end
    local last = info_key(get_info(true))
    refresh_timer = ez.system.set_interval(POLL_MS, function()
        local k = info_key(get_info(true))
        if k ~= last then
            last = k
            local sm = require("ezui.screen")
            local top = sm.peek and sm.peek()
            if top and top._def == Desktop and top._rebuild then
                top:_rebuild()
            end
            sm.invalidate()
        end
    end)
end

-- Redraw requests for the animated wallpaper. Only invalidates while the
-- Desktop is the top screen and the idle ladder is at stage 0 (not
-- dimmed, no screensaver, panel on), so the field costs nothing once an
-- app covers the Desktop or the device idles.
local function stop_anim()
    if anim_timer then
        ez.system.cancel_timer(anim_timer)
        anim_timer = nil
    end
end

local function start_anim()
    stop_anim()
    anim_on = desk_style() == "new" and anim_wanted()
    if not anim_on or not ez.system.set_interval then return end
    anim_timer = ez.system.set_interval(anim_ms(), function()
        local sm = require("ezui.screen")
        local top = sm.peek and sm.peek()
        if top and top._def == Desktop and sm.idle_stage == 0 then
            sm.invalidate()
        end
    end)
end

function Desktop:on_leave() stop_refresh(); stop_anim() end
function Desktop:on_exit() stop_refresh(); stop_anim() end

function Desktop:on_enter()
    start_refresh()
    start_anim()
    -- The field replaces the image entirely; skip decoding it.
    if anim_on then return end
    math.randomseed(ez.system.millis())
    refresh_wallpaper_prefs()

    -- Bootloop guard: if the last wallpaper load didn't clear its pending
    -- stamp (i.e. the device crashed mid-decode and rebooted), force the
    -- configured wallpaper back to the first built-in so we don't crash
    -- on the same file forever.
    local pending = ez.storage.get_pref("wp_load_pending", "")
    if pending and pending ~= "" then
        ez.log("[Desktop] Previous wallpaper load did not complete (" ..
               pending .. ") — reverting to " .. wallpaper_names[1])
        ez.storage.set_pref("wallpaper",      wallpaper_names[1])
        ez.storage.set_pref("wallpaper_path", "")
        ez.storage.set_pref("wp_load_pending", "")
        wallpaper_index = 1
    end

    -- Event-based auto-rotate. No wall-clock dependency, since the
    -- device often boots without one:
    --   "boot"  — advance once on the first desktop show of this boot.
    --   "shown" — advance every time the desktop becomes active
    --             (including returning from a sub-screen).
    --   "off"   — keep the current wallpaper.
    local rotate_mode = ez.storage.get_pref("wp_rotate", "boot")
    local should_rotate = false
    if rotate_mode == "shown" then
        should_rotate = true
    elseif rotate_mode == "boot" and not rotated_this_boot then
        should_rotate = true
    end
    if should_rotate then
        rotated_this_boot = true
        local name = advance_wallpaper_name()
        load_wallpaper(name)
        return
    end

    if not wallpaper_raw and not wallpaper_data then
        local custom = ez.storage.get_pref("wallpaper_path", "")
        if custom and #custom > 0 then
            load_wallpaper_path(custom)
        else
            local saved = ez.storage.get_pref("wallpaper", wallpaper_names[1])
            for i, name in ipairs(wallpaper_names) do
                if name == saved then wallpaper_index = i break end
            end
            load_wallpaper(wallpaper_names[wallpaper_index])
        end
    end
end

-- Debounce character hotkeys. The T-Deck keyboard re-emits held keycodes
-- every ~60ms (no release events for character keys), so a single tap fires
-- multiple events. Swallow any repeat within the cooldown window.
local CHAR_KEY_COOLDOWN_MS = 400
local last_char_key = nil
local last_char_time = 0

local function char_key_debounced(ch)
    local now = ez.system.millis()
    if ch == last_char_key and now - last_char_time < CHAR_KEY_COOLDOWN_MS then
        return true
    end
    last_char_key = ch
    last_char_time = now
    return false
end

function Desktop:handle_key(key)
    if key.special == "TAB" or key.character == "m" then
        local ui = require("ezui")
        ui.push_screen("$screens/menu.lua")
        return "handled"
    end
    if key.character == "w" then
        if char_key_debounced("w") then return "handled" end
        local name = advance_wallpaper_name()
        load_wallpaper(name)
        return "handled"
    end
    return nil
end

return Desktop
