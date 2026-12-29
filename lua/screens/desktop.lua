-- Desktop home screen: wallpaper (animated contours or an image), big
-- clock, a dock of four tiles and the key-hint bar.

local theme   = require("ezui.theme")
local node    = require("ezui.node")
local focus   = require("ezui.focus")
local text    = require("ezui.text")
local dl      = require("ezui.dl")

-- Fullscreen: the desktop draws its own top bar (node name on the left)
-- over the wallpaper.
-- dark_surface: the wallpapers are dark, so the Desktop draws in the dark
-- palette under the light theme too (see theme.with_palette).
local Desktop = { title = "Desktop", fullscreen = true, dark_surface = true }

-- Screen geometry
local W, H = theme.SCREEN_W, theme.SCREEN_H
local COLS = 4

-- Available wallpaper files (on LittleFS at /fs/wallpapers/NAME.jpg)
local wallpaper_names = {
    "astronaut", "autumn-tree", "ocean-sunset",
    "green-coastline", "underwater",
}
-- Wallpaper draw path:
--   wallpaper_raw  — 320×240 RGB565 blob in LGFX byte-order, blitted via
--                    d.draw_bitmap (~3 ms per frame). Preferred.
--   wallpaper_data — JPEG bytes, decoded via d.draw_jpeg (~55 ms per
--                    frame). Fallback, only hit when the PSRAM sprite alloc fails.
-- The raw blob is produced by decoding the JPEG/PNG into an off-screen
-- PSRAM sprite once per load and kept in RAM; every frame after that is
-- the raw blit. There is no on-flash cache: measured on hardware, reading
-- a 150 KB .rgb565 blob from LittleFS (~390 ms) was no faster than
-- reading the ~17 KB JPEG and decoding it (~120 + ~300 ms), and the old
-- cache kept one blob per wallpaper ever chosen (5.8 MB of LittleFS on a
-- long-lived device). Leftovers are removed by storage_usage.clear_cache()
-- the first time the Desktop is entered after boot.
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

local legacy_cache_cleared = false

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

local function build_gradient()
    if gradient_bands then return end
    gradient_bands = {}
    -- One row per band: 4 px bands showed visible steps.
    for i = 0, H - 1 do
        local t = i / (H - 1)
        local v = math.floor(40 * (1 - t) + 8 * t + 0.5)
        gradient_bands[i + 1] = {
            y = i,
            h = 1,
            color = ez.display.rgb(v, v, v + 5),
        }
    end
end

local function finish_load(image_bytes)
    -- Decode the JPEG/PNG into a sprite and switch the draw path to the
    -- raw blit of its pixel buffer.
    local fmt = detect_image_format(image_bytes) or "jpeg"
    local raw = decode_image_to_raw(image_bytes, fmt)
    if raw then
        wallpaper_raw = raw
        wallpaper_data = nil
        wallpaper_data_format = nil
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
        local data = async_read(image_path)
        if data and #data > 0 then
            finish_load(data)
        else
            ez.log("[Desktop] Wallpaper not found: " .. image_path)
        end
        -- Clear the pending stamp once control returns here -- either the
        -- raw decode succeeded, or it silently fell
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
    { label = "Messages", screen = "$screens/chat/messages.lua",
      solid = "msg", unread = true },
    { label = "Contacts", mod = "screens.chat.contacts", solid = "ppl" },
    { label = "Map",      mod = "screens.tools.map_loader", solid = "map" },
    { label = "Menu",     screen = "$screens/menu.lua", solid = "grid" },
}

-- Register desktop-specific node types

-- Animated contour wallpaper (pref wall_anim). Cached
-- here and refreshed in on_enter so draw() doesn't hit NVS every frame.
-- Contour wallpaper frame rate: pref `wall_fps` (1..12), default 8.
-- The frame rate only sets smoothness. The drift speed is fixed at 1/12
-- of the design's reference speed, and the boot splash uses the same
-- clock (contours::wallpaperTimeMs), so the Desktop continues from it.
local function contour_time()
    return ez.system.millis() // 12
end

-- Frugal halves the frame rate and survival caps it at 2 fps; the drift
-- speed does not depend on it, so the wallpaper only gets less smooth.
local function anim_ms()
    local fps = tonumber(ez.storage.get_pref("wall_fps", "8")) or 8
    if fps < 1 then fps = 1 elseif fps > 12 then fps = 12 end
    local ok, power = pcall(require, "services.power")
    local mode = ok and power.current_mode and power.current_mode() or "normal"
    if mode == "frugal" then fps = math.max(1, fps // 2)
    elseif mode == "survival" then fps = math.min(fps, 2) end
    return math.floor(1000 / fps)
end
local anim_on = false
local anim_timer = nil
-- Set further down, next to the timer code.
local resume_anim = function() end

local function anim_wanted()
    return ez.display.draw_contours ~= nil
        and ez.storage.get_pref("wall_anim", "1") ~= "0"
end

-- Push the wall_style pref into the C++ renderer. Called on enter, so a
-- style changed in Settings applies when the Desktop is shown again.
local function apply_wall_style()
    if ez.display.contour_style then
        ez.display.contour_style(ez.storage.get_pref("wall_style", "lines"))
    end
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
        if anim_on then
            resume_anim()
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

    end,
})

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
local ascii = require("util.charset").display

-- Notice stack (right side): signals that are already cached in RAM by
-- their services. Nothing here touches the network or SD; the update
-- result comes from services.update_check, which runs its own check.
local notices_mod = require("util.notices")

local function gather_notices()
    local sig = {}
    local errs = 0
    for _ in pairs(_G._BOOT_SVC_ERRORS or {}) do errs = errs + 1 end
    sig.boot_errors = errs
    local okp, power = pcall(require, "services.power")
    if okp and power.current_mode then sig.power_mode = power.current_mode() end
    if sig.power_mode and sig.power_mode ~= "normal" then
        sig.battery_pct = ez.system.get_battery_percent
            and ez.system.get_battery_percent() or nil
        sig.charging = ez.system.is_charging and ez.system.is_charging() or false
    end
    -- Unread DMs: name the newest conversation that has any. Only
    -- walk the conversation list when the cheap total says there is
    -- something to find.
    local okd, dm = pcall(require, "services.direct_messages")
    if okd and dm.get_total_unread then
        sig.dm_unread = dm.get_total_unread() or 0
        if sig.dm_unread > 0 and dm.get_conversations then
            local convs = 0
            for _, c in ipairs(dm.get_conversations()) do
                if (c.unread or 0) > 0 then
                    convs = convs + 1
                    if convs == 1 then
                        local nm = ascii(c.name or "")
                        if #nm > 12 then nm = nm:sub(1, 11) .. "." end
                        sig.dm_name, sig.dm_key = nm, c.pub_key_hex
                    end
                end
            end
            sig.dm_convs = convs
        end
    end
    local okn, notif = pcall(require, "services.notifications")
    if okn and notif.unread_count then sig.notif_unread = notif.unread_count() end
    local oku, upd = pcall(require, "services.update_check")
    if oku and upd.status then
        local st = upd.status()
        if st.available then sig.update = st.label end
    end
    local okr, ur = pcall(require, "services.ui_restore")
    if okr and ur.offer_label then sig.resume = ur.offer_label() end
    return notices_mod.build(sig)
end

local function notices_key(list)
    local t = {}
    for _, n in ipairs(list or {}) do t[#t + 1] = n.id .. "=" .. n.text end
    return table.concat(t, ",")
end

-- Snapshot of everything the desktop displays. Polled at most every
-- POLL_MS from draw() and from the on_enter interval so a full frame
-- never hits get_nodes() more than once.
local POLL_MS = 3000
local info = nil
local info_at = -POLL_MS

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
    r.unread = 0
    local ok, dm = pcall(require, "services.direct_messages")
    if ok and dm and dm.get_total_unread then
        r.unread = dm.get_total_unread() or 0
    end

    r.notices = gather_notices()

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
    return table.concat({ r.name or "", r.count,
        r.unread, r.clock, r.date, notices_key(r.notices) }, "|")
end

local function get_info(force)
    local now = ez.system.millis()
    if force or not info or now - info_at >= POLL_MS then
        info = compute_info()
        info_at = now
    end
    return info
end

-- Big clock and date line (Desktop board). Coordinates
-- are relative to the content area under the 20 px top bar; the body is
-- inset 12 px with 10 px top padding.
node.register("desk_info", {
    measure = function(n, max_w, max_h)
        return max_w, 64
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
        d.fill_rect(lx - 3, dy - 1, theme.text_width(r.date) + 6, theme.font_height() + 2, dl.c("INK"))
        d.draw_text(lx, dy, r.date, dl.c("MINT"))
    end,
})

local TILE = 40        -- dock tile edge (px)
-- Slot width incl. label: 60 px on the T-Deck, narrower on compact
-- panels so four slots still fit in 240 px, wider on wide panels.
local function tile_slot() return theme.M.DOCK_SLOT end
-- Dock tile: 40 x 40 with 5 px stepped corners, 24 px pixel icon. Resting: surface 1 with
-- a 1 px line ring and an accent icon. Focused: accent fill and an
-- accent-ink icon (tiles change fill only, no ring). Label below in
-- Ark 10, muted at rest, bold/text when focused. Messages shows
-- the unread counter on its top-right corner with a 2 px ink cut-out.
node.register("desk_tile", {
    focusable = true,

    measure = function(n, max_w, max_h)
        return tile_slot(), TILE + 2 + 14
    end,

    draw = function(n, d, x, y, w, h)
        local focused = n._focused
        local tx = x + (w - TILE) // 2
        local ty = y
        local mint = dl.c("MINT")
        if focused then
            dl.box(d, tx, ty, TILE, TILE, 5, mint)
        else
            dl.shadow(d, tx, ty, TILE, TILE, 5, 2, false, 22)
            dl.ring(d, tx, ty, TILE, TILE, 5, dl.c("LINE"), dl.c("S1"), 1)
        end
        if n.solid then
            dl.icon24(d, n.solid, tx + 8, ty + 8,
                focused and dl.c("MINT_INK") or mint)
        end

        local unread = n.badge and n.badge() or 0
        if unread > 0 then
            -- Hang the pill off the top-right corner. The Large-text
            -- counter (Spleen 8x16, 20 px tall) is lifted so its bottom,
            -- plus the 2 px cut-out, stays above the icon at ty + 8.
            local cw = dl.counter_width(unread)
            local cy = math.min(ty - 5, ty + 5 - theme.M.COUNTER_H)
            dl.counter(d, tx + TILE - cw + 4, cy, unread,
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
            -- Stay in the dock: notices are reached with Up.
            local nxt = focus.chain[focus.index + 1]
            if nxt and nxt.type == "desk_tile" then focus.next() end
            return "handled"
        end
        if key.special == "UP" then
            -- Up from the dock reaches the bottom notice card, if any.
            local last
            for _, c in ipairs(focus.chain) do
                if c.type == "desk_notice" then last = c end
            end
            if last then focus.set(last) end
            return "handled"
        end
        if key.special == "DOWN" then return "handled" end
        return nil
    end,
})

-- Open what a notice card points at.
local NOTICE_TARGETS = {
    update = "screens.settings.firmware_update",
    notifications = "screens.tools.notifications",
    search = "screens.tools.search",
    logs   = "screens.tools.logs",
    power  = "screens.settings.power_settings",
}

local function open_notice(action, arg)
    if action == "resume" then
        local ur = require("services.ui_restore")
        spawn(function() ur.resume() end)
        info_at = -POLL_MS
        return
    end
    if action == "dm" then
        local screen_mod = require("ezui.screen")
        if arg then
            local DMConv = require("screens.chat.dm_conversation")
            screen_mod.push(screen_mod.create(DMConv, { contact_key = arg }))
        else
            require("ezui").push_screen("$screens/chat/messages.lua")
        end
        return
    end
    local mod = NOTICE_TARGETS[action]
    if not mod then return end
    local screen_mod = require("ezui.screen")
    local ok, def = pcall(require, mod)
    if ok and def then screen_mod.push(screen_mod.create(def, {})) end
end

local function notice_w()
    return 132 + 10 * ((theme.M.TOP_H - 20) // 6)
end

-- Fit a notice text into at most two lines of `avail` px: break at the
-- last space that fits, cut the second line with "..". Large text sizes
-- need the second line ("Update" / "0.1.3").
local function cut(str, avail)
    if theme.text_width(str) <= avail then return str end
    while #str > 1 and theme.text_width(str .. "..") > avail do
        str = str:sub(1, -2)
    end
    return str .. ".."
end

local function notice_lines(text, avail)
    if theme.text_width(text) <= avail then return { text } end
    local best
    for i = #text, 1, -1 do
        if text:sub(i, i) == " " and theme.text_width(text:sub(1, i - 1)) <= avail then
            best = i
            break
        end
    end
    if not best then return { cut(text, avail) } end
    return { text:sub(1, best - 1), cut(text:sub(best + 1), avail) }
end

local function notice_text_x(w)
    local pad = theme.SP.s + 2
    return pad + 16 + theme.SP.s, w - 2 * pad - 16 - theme.SP.s
end

-- Notice card: translucent ink box, 16 px icon in the notice's tone,
-- one or two lines of body text. Focused: dl.focus_box (S2 fill +
-- accent ring), like other focusable rows.
node.register("desk_notice", {
    focusable = true,
    measure = function(n, max_w, max_h)
        dl.font("body")
        local w = notice_w()
        local _, avail = notice_text_x(w)
        local lines = #notice_lines(n.text or "", avail)
        local h = math.max(16, lines * theme.font_height()) + 2 * theme.SP.s + 2
        return w, h
    end,
    draw = function(n, d, x, y, w, h)
        if n._focused then
            dl.focus_box(d, x, y, w, h, 4)
        else
            dl.box(d, x, y, w, h, 4, dl.c("INK"), 190)
        end
        local pad = theme.SP.s + 2
        dl.icon(d, n.icon or "info", x + pad, y + (h - 16) // 2,
            dl.c(n.tone or "ACCENT"))
        dl.font("body")
        local off, avail = notice_text_x(w)
        local lines = notice_lines(n.text or "", avail)
        local fh = theme.font_height()
        local ty = y + (h - #lines * fh) // 2
        for i, l in ipairs(lines) do
            d.draw_text(x + off, ty + (i - 1) * fh, l, dl.c("TEXT"))
        end
    end,
    on_activate = function(n)
        local ok, ui_sounds = pcall(require, "services.ui_sounds")
        if ok then ui_sounds.play("button") end
        open_notice(n.action, n.arg)
        return "handled"
    end,
    on_key = function(n, key)
        local sp = key.special
        if sp == "UP" then
            local prev = focus.chain[focus.index - 1]
            if prev and prev.type == "desk_notice" then focus.prev() end
            return "handled"
        elseif sp == "DOWN" then
            local nxt = focus.chain[focus.index + 1]
            if nxt and nxt.type == "desk_notice" then
                focus.next()
            else
                -- Back to the dock tile nearest the column (Menu).
                local tile
                for _, c in ipairs(focus.chain) do
                    if c.type == "desk_tile" then tile = c end
                end
                if tile then focus.set(tile) end
            end
            return "handled"
        elseif sp == "LEFT" or sp == "RIGHT" then
            return "handled"
        end
        return nil
    end,
})

-- Key hints. The device has no Tab key; the desktop opens the menu on
-- "m" with or without Alt (see Desktop:handle_key). The hint names
-- Alt+M, the menu key that works on every screen.
local HINTS = {
    { "enter", "open" },
    { "Alt+M", "menu" },
    { "Q",     "quick" },
    { "N",     "alerts" },
    { "S",     "search" },
}


-- ---------------------------------------------------------------------------
-- Desktop screen definition
-- ---------------------------------------------------------------------------

function Desktop:build(state)
    local row_icons = {}
    for _, def in ipairs(icon_defs) do
        row_icons[#row_icons + 1] = {
            type = "desk_tile",
            label = def.label,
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
                    if def.screen == "$screens/menu.lua" then
                        ui.push_cached(def.screen)
                    else
                        ui.push_screen(def.screen)
                    end
                end
            end,
        }
    end

    -- Four slots spread across the screen width minus 16 px dock padding
    -- on each side (on the T-Deck: four 60 px slots across 288 px).
    local gap = math.max(0, (W - 32 - COLS * tile_slot()) // (COLS - 1))
    local r = get_info()
    -- Cards stack down from under the top bar and stop above the dock
    -- (tile slot 56 px + 6 px spacer + hint bar); at large text sizes
    -- fewer of them fit, and the lowest-priority ones are dropped.
    local cards = {}
    local top = theme.M.TOP_H + theme.SP.m
    local limit = H - theme.M.HINT_H - 6 - (TILE + 16) - theme.SP.s
    local used = top
    for _, nt in ipairs(r.notices or {}) do
        local card = { type = "desk_notice", icon = nt.icon,
            tone = nt.tone, text = nt.text, action = nt.action, arg = nt.arg }
        local _, ch = node.measure(card, notice_w(), H)
        if used + ch > limit then break end
        used = used + ch + theme.SP.s
        cards[#cards + 1] = card
    end
    local notice_layer = { type = "spacer", h = 0, grow = 0 }
    if #cards > 0 then
        notice_layer = {
            type = "vbox", gap = theme.SP.s,
            padding = { top, 12, 0,
                        W - 12 - notice_w() },
            children = cards,
        }
    end
    return {
        type = "zstack",
        children = {
            { type = "wallpaper" },
            {
                type = "vbox", gap = 0, children = {
                    { type = "dl_top_bar", label = r.name, no_line = true, glass = true,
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
                    { type = "dl_hint_bar", hints = HINTS, glass = true },
                },
            },
            -- Last in the tree so the dock tiles keep focus indexes 1..4
            -- whether or not cards are shown.
            notice_layer,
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

-- The desktop shows data the global status poll doesn't track (node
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
    if not ez.system.set_interval then return end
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

-- Redraw requests for the animated wallpaper: a timer that invalidates the
-- screen while the Desktop is the top screen and the idle ladder is at
-- stage 0. Once the device dims, shows the screensaver or turns the panel
-- off, the timer cancels itself (`anim_parked`): every firing would wake
-- the CPU from light sleep and run a main-loop pass for nothing. The
-- wallpaper node's draw() starts it again; a wake always requests a frame
-- (screen.notify_input() sets dirty).
--
-- The animation also pauses after ANIM_IDLE_MS without input, before the
-- dim step. A moving wallpaper costs about 30 mA of processor time (7.5
-- full frames a second) against about 5 mA for a still screen, and nobody
-- is looking after half a minute. The last frame stays on screen; the
-- next key, trackball step or touch starts it again where the clock is
-- now (the drift is derived from millis(), so there is no jump back).
-- Frames drawn for other reasons while paused (clock, status poll) still
-- render the field at the current time, they just do not restart the
-- timer.
local ANIM_IDLE_MS = 25000
local anim_parked = false
local anim_idle_paused = false

local function stop_anim()
    if anim_timer then
        ez.system.cancel_timer(anim_timer)
        anim_timer = nil
    end
    anim_parked = false
    anim_idle_paused = false
end

local run_anim_timer

local function anim_tick()
    local sm = require("ezui.screen")
    local top = sm.peek and sm.peek()
    if not (top and top._def == Desktop) then return end
    if sm.idle_stage ~= 0 then
        stop_anim()
        anim_parked = true
    elseif ez.system.millis() - (sm.last_input_time or 0) >= ANIM_IDLE_MS then
        stop_anim()
        anim_idle_paused = true
        -- Resume on the first input. The hook is one-shot and checks the
        -- flag, so a Desktop that was left or re-entered meanwhile (which
        -- clears the flag in stop_anim) is not touched.
        sm.once_on_input(function()
            if not anim_idle_paused then return end
            anim_idle_paused = false
            local t = sm.peek and sm.peek()
            if anim_on and t and t._def == Desktop then
                run_anim_timer()
                sm.invalidate()
            end
        end)
    else
        sm.invalidate()
    end
end

run_anim_timer = function()
    anim_parked = false
    anim_idle_paused = false
    anim_timer = ez.system.set_interval(anim_ms(), anim_tick)
end

-- Called from the wallpaper draw: restart a parked timer once the ladder
-- is back at stage 0. A wake from dim / screensaver / panel-off is an
-- input, so the idle pause has ended by then as well.
resume_anim = function()
    if anim_parked and require("ezui.screen").idle_stage == 0 then
        run_anim_timer()
    end
end

local function start_anim()
    stop_anim()
    anim_on = anim_wanted()
    apply_wall_style()
    if not anim_on or not ez.system.set_interval then return end
    run_anim_timer()
end

-- A finished update check changes the notice stack: refresh at once
-- instead of waiting for the next 3 s poll.
ez.bus.subscribe("update/status", function()
    get_info(true)
    local sm = require("ezui.screen")
    local top = sm.peek and sm.peek()
    if top and top._def == Desktop and top._rebuild then top:_rebuild() end
    sm.invalidate()
end)

-- Re-time the wallpaper when the power tier changes while it runs.
ez.bus.subscribe("power/mode_changed", function()
    if anim_timer then start_anim() end
end)

-- Test hook: true while the wallpaper animation is paused for lack of input.
function Desktop._anim_idle_paused() return anim_idle_paused end

function Desktop:on_leave() stop_refresh(); stop_anim() end
function Desktop:on_exit() stop_refresh(); stop_anim() end

function Desktop:on_enter()
    -- Compile the main menu in the background once per boot so the first
    -- open does not pay for it (~65 ms) while the user waits.
    if not package.loaded["screens.menu"] then
        ez.system.set_timer(3000, function()
            if not package.loaded["screens.menu"] then
                pcall(require, "screens.menu")
            end
        end)
    end
    -- Once per boot, in the background: delete the legacy on-flash
    -- wallpaper cache (see the header comment). Runs even when the
    -- contour field replaces the image, so old caches always go.
    if not legacy_cache_cleared then
        legacy_cache_cleared = true
        spawn(function() require("services.storage_usage").clear_cache(true) end)
    end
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

-- Character hotkeys act once per press: a held key's repeat events
-- (key["repeat"]) are swallowed so holding 'n' doesn't open the screen
-- several times. Separate taps are never debounced (issue #669).
local function char_key_debounced(key)
    return key["repeat"] == true
end

function Desktop:handle_key(key)
    -- q: quick settings sheet (also Shift+Alt+Q on every screen).
    if key.character == "q" and not key.alt then
        local scr = require("ezui.screen")
        local def = require("screens.dialog.quick_settings")
        scr.push(scr.create(def, def.initial_state()))
        return "handled"
    end
    if key.special == "TAB" or key.character == "m" then
        local ui = require("ezui")
        ui.push_cached("$screens/menu.lua")
        return "handled"
    end
    if key.character == "u" then
        local ok, upd = pcall(require, "services.update_check")
        if ok and upd.status().available then
            if char_key_debounced(key) then return "handled" end
            open_notice("update")
            return "handled"
        end
    end
    -- n: notification list, s: search. Bare letters are free here: the
    -- Desktop has no text entry.
    if key.character == "n" and not key.alt then
        if char_key_debounced(key) then return "handled" end
        open_notice("notifications")
        return "handled"
    end
    if key.character == "s" and not key.alt then
        if char_key_debounced(key) then return "handled" end
        open_notice("search")
        return "handled"
    end
    if key.character == "w" then
        if char_key_debounced(key) then return "handled" end
        local name = advance_wallpaper_name()
        load_wallpaper(name)
        return "handled"
    end
    return nil
end

return Desktop
