-- Desktop home screen
-- Wallpaper plus either the "new" clock/mesh/dock layout or the
-- "classic" 48px icon row, selected by the desk_style pref.

local theme   = require("ezui.theme")
local node    = require("ezui.node")
local focus   = require("ezui.focus")
local text    = require("ezui.text")
local icons   = require("ezui.icons")
local shadows = require("ezui.shadows")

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
    { label = "Messages", icon = icons.mail,    screen = "$screens/chat/messages.lua" },
    { label = "Contacts", icon = icons.users,   mod = "screens.chat.contacts" },
    { label = "Map",      icon = icons.globe,   mod = "screens.tools.map_loader" },
    { label = "More",     icon = icons.more_horiz, screen = "$screens/menu.lua",
      new_label = "Menu" },
}

-- Register desktop-specific node types

node.register("wallpaper", {
    measure = function(n, max_w, max_h)
        return max_w, max_h
    end,
    draw = function(n, d, x, y, w, h)
        -- Wallpapers are authored at the full 320x240 panel size. The
        -- desktop sits under the global status bar, so the zstack would
        -- otherwise allocate the reduced content area and clip the image.
        -- Draw edge-to-edge; the opaque status bar covers the top strip.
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

local TILE      = 38   -- dock tile edge (px)
local TILE_SLOT = 54   -- width reserved per tile incl. its label
local TILE_R    = 10   -- tile corner radius
local DOCK_SIDE = 20   -- left/right inset of the dock row
local HINT_H    = 14   -- hint bar height at the bottom of the screen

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

-- Draw ``s`` with a 1px dark halo so it stays legible on any wallpaper.
local function draw_halo_text(d, x, y, s, fg, halo)
    d.draw_text(x - 1, y, s, halo)
    d.draw_text(x + 1, y, s, halo)
    d.draw_text(x, y - 1, s, halo)
    d.draw_text(x, y + 1, s, halo)
    d.draw_text(x + 1, y + 1, s, halo)
    d.draw_text(x, y, s, fg)
end

node.register("desk_info", {
    measure = function(n, max_w, max_h)
        return max_w, 98
    end,
    draw = function(n, d, x, y, w, h)
        local r = get_info()
        local ink   = theme.color("DESK_HINT")
        local text_c = theme.color("DESK_TEXT")
        local muted = theme.color("DESK_MUTED")
        local mint  = theme.color("MINT")
        local lx = x + 14

        -- Big clock: the largest bitmap font (Spleen 16x32).
        theme.set_font("large")
        local cy = y + 12
        draw_halo_text(d, lx, cy, r.clock, text_c, ink)
        local clock_h = theme.font_height()

        -- Date line on a dark backing chip, mono, in mint.
        theme.set_font("tiny")
        local dy = cy + clock_h + 4
        local dw = theme.text_width(r.date)
        local dh = theme.font_height()
        d.fill_round_rect(lx - 3, dy - 1, dw + 6, dh + 2, 3, ink)
        d.draw_text(lx, dy, r.date, mint)

        -- Mesh pill: dot, node count, hop/RSSI detail and unread badge.
        local py = dy + dh + 10
        local ph = 22
        local parts = {}
        theme.set_font("small_aa")
        local count_s = r.radio_ok
            and (r.count .. (r.count == 1 and " node" or " nodes"))
            or "radio off"
        local count_w = theme.text_width(count_s)
        local detail
        if r.hops or r.rssi then
            local seg = {}
            if r.hops then
                seg[#seg + 1] = r.hops .. (r.hops == 1 and " hop" or " hops")
            end
            if r.rssi then seg[#seg + 1] = r.rssi .. " dBm" end
            detail = table.concat(seg, " - ")
        end
        theme.set_font("tiny")
        local detail_w = detail and theme.text_width(detail) or 0
        local badge
        if r.unread and r.unread > 0 then
            badge = (r.unread > 99 and "99+" or tostring(r.unread)) .. " NEW"
        end
        theme.set_font("tiny_aa", "bold")
        local badge_w = badge and (theme.text_width(badge) + 8) or 0

        local pw = 8 + 6 + 8 + count_w
        if detail then pw = pw + 8 + detail_w end
        if badge then pw = pw + 8 + badge_w end
        pw = pw + 8
        d.fill_round_rect(lx - 3, py, pw, ph, 8, theme.color("DESK_PANEL"))
        d.draw_round_rect(lx - 3, py, pw, ph, 8, theme.color("DESK_BORDER"))

        local ix = lx - 3 + 8
        local mid = py + math.floor(ph / 2)
        d.fill_circle(ix + 3, mid, 3, r.radio_ok and mint or muted)
        ix = ix + 6 + 8

        theme.set_font("small_aa")
        d.draw_text(ix, mid - math.floor(theme.font_height() / 2), count_s, text_c)
        ix = ix + count_w + 8

        if detail then
            theme.set_font("tiny")
            d.draw_text(ix, mid - math.floor(theme.font_height() / 2), detail, muted)
            ix = ix + detail_w + 8
        end

        if badge then
            theme.set_font("tiny_aa", "bold")
            local bh = theme.font_height() + 2
            d.fill_round_rect(ix, mid - math.floor(bh / 2), badge_w, bh, 3, mint)
            d.draw_text(ix + 4, mid - math.floor(bh / 2) + 1, badge,
                theme.color("MINT_INK"))
        end
        theme.set_font("medium_aa")
    end,
})

-- Glyph recolouring for the focused tile. Icon PNGs are white glyphs on
-- transparency and the display API cannot tint, so the 16px glyph is
-- rendered once onto a sprite filled with the tile colour, and every
-- pixel is remapped from the bg->white ramp onto a bg->fg ramp (which
-- keeps the anti-aliased edges). Cached per icon and colour pair.
local tint_cache = {}

local function unpack565(v)
    return (v >> 11) & 0x1F, (v >> 5) & 0x3F, v & 0x1F
end

local function tinted_icon(png, bg, fg)
    local per_icon = tint_cache[png]
    if not per_icon then per_icon = {}; tint_cache[png] = per_icon end
    local key = bg .. ":" .. fg
    local hit = per_icon[key]
    if hit then return hit end
    local s = ez.display.create_sprite(16, 16)
    if not s then return nil end
    s:clear(bg)
    s:draw_png(0, 0, png)
    local raw = s:get_raw()
    if not raw or #raw ~= 16 * 16 * 2 then s:destroy(); return nil end

    -- Byte order of the raw buffer is detected from the corner pixel,
    -- which is guaranteed to be the plain background colour.
    local a, b = raw:byte(1, 2)
    local big_endian = ((a << 8) | b) == bg

    -- Use the channel with the widest bg->white range to estimate the
    -- glyph's coverage at each pixel.
    local br, bgg, bb = unpack565(bg)
    local fr, fgg, fb = unpack565(fg)
    local ranges = { 31 - br, 63 - bgg, 31 - bb }
    local ch = 1
    if ranges[2] / 2 > ranges[ch] then ch = 2 end
    if ranges[3] > ranges[ch] * (ch == 2 and 0.5 or 1) then ch = 3 end
    local range = ranges[ch]
    if range <= 0 then s:destroy(); return nil end

    local out = {}
    for i = 1, #raw, 2 do
        local hi, lo = raw:byte(i, i + 1)
        local v = big_endian and ((hi << 8) | lo) or ((lo << 8) | hi)
        local pr, pg, pb = unpack565(v)
        local c = (ch == 1 and pr) or (ch == 2 and pg) or pb
        local base = (ch == 1 and br) or (ch == 2 and bgg) or bb
        local t = (c - base) / range
        if t < 0 then t = 0 elseif t > 1 then t = 1 end
        local nr = math.floor(br + (fr - br) * t + 0.5)
        local ng = math.floor(bgg + (fgg - bgg) * t + 0.5)
        local nb = math.floor(bb + (fb - bb) * t + 0.5)
        local nv = (nr << 11) | (ng << 5) | nb
        if big_endian then
            out[#out + 1] = string.char(nv >> 8, nv & 0xFF)
        else
            out[#out + 1] = string.char(nv & 0xFF, nv >> 8)
        end
    end
    s:set_raw(table.concat(out))
    per_icon[key] = s
    return s
end

node.register("desk_tile", {
    focusable = true,

    measure = function(n, max_w, max_h)
        theme.set_font("small_aa")
        return TILE_SLOT, TILE + 3 + theme.font_height()
    end,

    draw = function(n, d, x, y, w, h)
        local focused = n._focused
        local tx = x + math.floor((w - TILE) / 2)
        local ty = y
        local mint = theme.color("MINT")
        local fill = focused and mint or theme.color("DESK_PANEL")

        if focused then
            -- Ring: 1px ink gap, then 1px mint outline around the tile.
            d.draw_round_rect(tx - 2, ty - 2, TILE + 4, TILE + 4, TILE_R + 2, mint)
            d.draw_round_rect(tx - 1, ty - 1, TILE + 2, TILE + 2, TILE_R + 1,
                theme.color("DESK_HINT"))
        end
        d.fill_round_rect(tx, ty, TILE, TILE, TILE_R, fill)
        if not focused then
            d.draw_round_rect(tx, ty, TILE, TILE, TILE_R, theme.color("DESK_BORDER"))
        end

        local png = n.icon and n.icon.sm
        if png then
            local gx = tx + math.floor((TILE - 16) / 2)
            local gy = ty + math.floor((TILE - 16) / 2)
            local ink = theme.color("MINT_INK")
            local sp = focused and ink ~= 0xFFFF and tinted_icon(png, mint, ink)
            if sp then
                sp:push(gx, gy)
            else
                d.draw_png(gx, gy, png)
            end
        end

        local label = n.label or ""
        if focused then
            theme.set_font("small_aa", "bold")
        else
            theme.set_font("small_aa")
        end
        local lw = theme.text_width(label)
        local lx = x + math.floor((w - lw) / 2)
        local ly = ty + TILE + 3
        d.draw_text(lx + 1, ly + 1, label, theme.color("DESK_HINT"))
        d.draw_text(lx, ly, label,
            focused and theme.color("DESK_TEXT") or theme.color("DESK_MUTED"))
        theme.set_font("medium_aa")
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
    { "Enter", "open" },
    { "<- ->", "move" },
    { "M",     "menu" },
}

node.register("desk_hint", {
    measure = function(n, max_w, max_h)
        return max_w, HINT_H
    end,
    draw = function(n, d, x, y, w, h)
        d.fill_rect(x, y, w, h, theme.color("DESK_HINT"))
        theme.set_font("tiny_aa")
        local fh = theme.font_height()
        local ty = y + math.floor((h - fh) / 2)
        local widths, total = {}, 0
        for i, hnt in ipairs(HINTS) do
            local kw = theme.text_width(hnt[1]) + 6
            local lw = theme.text_width(hnt[2])
            widths[i] = { kw, lw }
            total = total + kw + 3 + lw
        end
        local gap = math.floor((w - 16 - total) / (#HINTS - 1))
        local hx = x + 8
        for i, hnt in ipairs(HINTS) do
            local kw, lw = widths[i][1], widths[i][2]
            d.draw_round_rect(hx, y + 2, kw, h - 4, 2, theme.color("DESK_BORDER"))
            d.draw_text(hx + 3, ty, hnt[1], theme.color("DESK_TEXT"))
            d.draw_text(hx + kw + 3, ty, hnt[2], theme.color("DESK_MUTED"))
            hx = hx + kw + 3 + lw + gap
        end
        theme.set_font("medium_aa")
    end,
})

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

    if style == "new" then
        local gap = math.floor((W - 2 * DOCK_SIDE - COLS * TILE_SLOT) / (COLS - 1))
        return {
            type = "zstack",
            children = {
                { type = "wallpaper", plain = true },
                {
                    type = "vbox", gap = 0, children = {
                        { type = "desk_info" },
                        { type = "spacer", grow = 1 },
                        {
                            type = "hbox",
                            gap = gap,
                            padding = { 0, DOCK_SIDE, 0, DOCK_SIDE },
                            children = row_icons,
                        },
                        { type = "spacer", h = 6, grow = 0 },
                        { type = "desk_hint" },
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

-- Status bar additions for the new style: full node name on the left,
-- heard-node count and LoRa bars on the right, no centred title.
function Desktop.status_extras(inst)
    if desk_style() ~= "new" then return nil end
    local r = get_info()
    return {
        left_label = r.name,
        mesh_nodes = r.radio_ok and r.count or nil,
        mesh_bars  = r.bars,
        hide_title = true,
    }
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
            require("ezui.screen").invalidate()
        end
    end)
end

function Desktop:on_leave() stop_refresh() end
function Desktop:on_exit() stop_refresh() end

function Desktop:on_enter()
    start_refresh()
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
