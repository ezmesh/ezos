-- ezui.dl: drawing kit for the 2026 design language ("mint on ink").
--
-- Shared by the screens that follow the design proposal when the
-- desk_style pref is "new" (Desktop and Menu so far). Provides:
--   * the palette (ink, surfaces, line, text, muted, accent);
--   * font roles mapped onto the firmware fonts (Atkinson Hyperlegible
--     Next 11/13/17, Cozette 6x13 mono, Spleen 16x32 clock);
--   * solid icons rasterised from tools/gen_solid_icons.py, blended once
--     onto a known background and cached as sprites;
--   * the 20 px top bar, the 16 px key-hint bar and the counter pill,
--     registered as node types "dl_top_bar" and "dl_hint_bar".
--
-- Geometry: 20 px top bar + 204 px content + 16 px hint bar = 240.

local theme = require("ezui.theme")
local node  = require("ezui.node")

local dl = {}

dl.TOP_H  = 20
dl.HINT_H = 16
dl.ROW_H  = 28

-- ---------------------------------------------------------------------------
-- Palette. Fixed colours from the design board; the accent follows the
-- theme's MINT token so a future accent picker only has to change that.
-- ---------------------------------------------------------------------------

local function rgb(hex)
    return ez.display.rgb((hex >> 16) & 0xFF, (hex >> 8) & 0xFF, hex & 0xFF)
end

local FIXED = {
    INK   = 0x0A0E10,   -- background
    S1    = 0x11181B,   -- surface 1: fields, tiles
    S2    = 0x1A2428,   -- surface 2: focus, sheets, counters
    LINE  = 0x2B383E,   -- dividers, 1 px rings
    TEXT  = 0xE6F0EC,   -- primary text
    MUTED = 0x97AAA4,   -- secondary text
    AMBER = 0xFFB454,   -- warnings, low battery
    RED   = 0xFF7A6B,   -- destructive, critical battery
}
local cache565 = {}

function dl.c(name)
    if name == "MINT" or name == "MINT_INK" then return theme.color(name) end
    local v = cache565[name]
    if not v then
        v = rgb(FIXED[name] or 0xFF00FF)
        cache565[name] = v
    end
    return v
end

-- ---------------------------------------------------------------------------
-- Font roles
-- ---------------------------------------------------------------------------

local ROLES = {
    body   = { "next13", "regular" },  -- labels, body
    title  = { "next13", "bold" },     -- row titles in bars, headings
    sec    = { "next11", "medium" },   -- secondary text, dock labels
    sec_b  = { "next11", "bold" },     -- focused dock label
    dialog = { "next17", "bold" },     -- dialogs, empty states
    mono   = { "mono", "regular" },    -- machine data (Cozette 6x13)
    clock  = { "large", "regular" },   -- Spleen 16x32
}

function dl.font(role)
    local r = ROLES[role] or ROLES.body
    theme.set_font(r[1], r[2])
end

-- Keep only printable ASCII; peer-supplied names would otherwise render
-- as missing-glyph boxes.
function dl.ascii(s)
    return (tostring(s or ""):gsub("[^\32-\126]", "?"))
end

-- Draw ``s`` in Cozette twice, 1 px apart, for the 2 px "bold" strokes
-- the counters use.
function dl.mono_bold(d, x, y, s, color)
    d.draw_text(x, y, s, color)
    d.draw_text(x + 1, y, s, color)
end

-- ---------------------------------------------------------------------------
-- Solid icons
-- ---------------------------------------------------------------------------

local icon_data = nil
local icon_cache = {}

local function unpack565(v)
    return (v >> 11) & 0x1F, (v >> 5) & 0x3F, v & 0x1F
end

-- Build a sprite holding icon ``name`` in ``fg`` over a solid ``bg``.
-- Blending happens once here, so drawing is a plain sprite push.
local function build_icon(name, fg, bg)
    icon_data = icon_data or require("ezui.solid_icons")
    local ic = icon_data[name]
    if not ic then return nil end
    local n = ic.size
    local s = ez.display.create_sprite(n, n)
    if not s then return nil end
    s:clear(bg)
    local raw = s:get_raw()
    if not raw or #raw ~= n * n * 2 then s:destroy(); return nil end
    local a1, b1 = raw:byte(1, 2)
    local big_endian = ((a1 << 8) | b1) == bg

    local br, bgc, bb = unpack565(bg)
    local fr, fgc, fb = unpack565(fg)
    local out = {}
    local alpha = ic.a
    for i = 1, n * n do
        local a = tonumber(alpha:sub(i, i), 16) or 0
        local v
        if a == 0 then
            v = bg
        elseif a == 15 then
            v = fg
        else
            local r = br + ((fr - br) * a + 7) // 15
            local g = bgc + ((fgc - bgc) * a + 7) // 15
            local b = bb + ((fb - bb) * a + 7) // 15
            v = (r << 11) | (g << 5) | b
        end
        if big_endian then
            out[i] = string.char(v >> 8, v & 0xFF)
        else
            out[i] = string.char(v & 0xFF, v >> 8)
        end
    end
    s:set_raw(table.concat(out))
    return { sprite = s, size = n }
end

-- Draw icon ``name`` with its top-left at (x, y). ``bg`` must be the
-- colour already under the icon. Returns the icon size, or nil when the
-- icon is unknown.
function dl.icon(d, name, x, y, fg, bg)
    local key = name .. ":" .. fg .. ":" .. bg
    local e = icon_cache[key]
    if e == nil then
        e = build_icon(name, fg, bg) or false
        icon_cache[key] = e
    end
    if not e then return nil end
    e.sprite:push(x, y)
    return e.size
end

function dl.has_icon(name)
    icon_data = icon_data or require("ezui.solid_icons")
    return icon_data[name] ~= nil
end

-- ---------------------------------------------------------------------------
-- Indicators
-- ---------------------------------------------------------------------------

-- Outlined battery, 18 x 8 including the nub. Fill is accent normally,
-- amber at or below 20 %, red at or below 10 %.
function dl.battery(d, x, y, pct)
    local line = dl.c("MUTED")
    d.draw_rect(x, y, 16, 8, line)
    d.fill_rect(x + 16, y + 2, 2, 4, line)
    if pct then
        local fill = dl.c("MINT")
        if pct <= 10 then fill = dl.c("RED")
        elseif pct <= 20 then fill = dl.c("AMBER") end
        local w = math.floor(12 * math.max(0, math.min(100, pct)) / 100 + 0.5)
        if w > 0 then d.fill_rect(x + 2, y + 2, w, 4, fill) end
    end
    return 18
end

-- Three rising 2 px bars, 10 px wide. ``bars`` 0..3.
function dl.bars(d, x, y_bottom, bars)
    for i = 1, 3 do
        local h = 2 + i * 3
        d.fill_rect(x + (i - 1) * 4, y_bottom - h, 2, h,
            i <= (bars or 0) and dl.c("TEXT") or dl.c("LINE"))
    end
    return 10
end

-- Mesh mark: 6 x 6 accent square.
function dl.mesh_mark(d, x, y)
    d.fill_rect(x, y, 6, 6, dl.c("MINT"))
    return 6
end

-- Counter pill: numbers only, 1..99 then "99+". ``quiet`` uses grey
-- digits instead of accent. ``fill`` is the pill colour (surface 2 by
-- default). With ``cutout`` a 2 px ring in that colour is drawn first so
-- the pill reads as cut out of whatever it overlaps. (x, y) is the
-- pill's top-left; returns its width.
function dl.counter_width(n)
    local s = n > 99 and "99+" or tostring(n)
    return #s * 6 + 1 + 6, s
end

function dl.counter(d, x, y, n, opts)
    opts = opts or {}
    local w, s = dl.counter_width(n)
    local h = 13
    if opts.cutout then
        d.fill_round_rect(x - 2, y - 2, w + 4, h + 4, 6, opts.cutout)
    end
    d.fill_round_rect(x, y, w, h, 4, opts.fill or dl.c("S2"))
    dl.font("mono")
    dl.mono_bold(d, x + 3, y, s, opts.quiet and dl.c("MUTED") or dl.c("MINT"))
    return w
end

-- ---------------------------------------------------------------------------
-- Top bar (20 px): left = back chevron + title, or a muted mono label;
-- right = mesh count, Wi-Fi bars, battery, clock.
-- ---------------------------------------------------------------------------

node.register("dl_top_bar", {
    measure = function(n, max_w, max_h)
        return max_w, dl.TOP_H
    end,
    draw = function(n, d, x, y, w, h)
        local st = require("ezui.screen").status
        d.fill_rect(x, y, w, h, dl.c("INK"))
        if not n.no_line then
            d.draw_hline(x, y + h - 1, w, dl.c("LINE"))
        end
        local ty = y + 4

        -- Right cluster, laid out right to left.
        dl.font("mono")
        local rx = x + w - 8
        if st.time then
            rx = rx - #st.time * 6
            d.draw_text(rx, ty, st.time, dl.c("TEXT"))
            rx = rx - 6
        end
        if st.battery then
            if st.charging then
                rx = rx - 6
                d.draw_text(rx, ty, "+", dl.c("MINT"))
                rx = rx - 1
            end
            rx = rx - 18
            dl.battery(d, rx, y + 6, st.battery)
            rx = rx - 6
        end
        if st.wifi_bars then
            rx = rx - 10
            dl.bars(d, rx, y + 14, st.wifi_bars)
            rx = rx - 6
        end
        if n.mesh_count then
            local s = tostring(n.mesh_count)
            rx = rx - #s * 6
            d.draw_text(rx, ty, s, dl.c("TEXT"))
            rx = rx - 2 - 6
            dl.mesh_mark(d, rx, y + 7)
            rx = rx - 6
        end

        -- Left side.
        local lx = x + 8
        if st.radio_ok == false then
            d.draw_text(lx, ty, "!RF", dl.c("RED"))
            lx = lx + 24
        end
        if n.back then
            d.draw_text(lx, ty, "\u{2039}", dl.c("MINT"))
            lx = lx + 10
        end
        if n.title then
            dl.font("title")
            local fh = theme.font_height()
            local title = n.title
            local text = require("ezui.text")
            if theme.text_width(title) > rx - lx - 4 then
                title = text.truncate(title, rx - lx - 4)
            end
            d.draw_text(lx, y + (h - fh) // 2, title, dl.c("TEXT"))
        elseif n.label then
            dl.font("mono")
            local maxc = (rx - lx - 4) // 6
            local s = n.label
            if #s > maxc then s = s:sub(1, math.max(0, maxc)) end
            d.draw_text(lx, ty, s, dl.c("MUTED"))
        end
    end,
})

-- ---------------------------------------------------------------------------
-- Hint bar (16 px): boxed keycaps followed by what the key does.
-- Keys: "enter", "back", "lr" (trackball left/right), "ud", or any short
-- string drawn as-is (e.g. "M").
-- ---------------------------------------------------------------------------

local KEY_GLYPHS = {
    enter = "\u{21B5}",
    lr    = "\u{25C0}\u{25B6}",
}

-- Backspace glyph (no Cozette character): 8 x 7 arrow-tipped tab with a
-- 2 px cross cut out.
local function draw_backspace(d, x, y, fg, bg)
    d.fill_triangle(x, y + 3, x + 3, y, x + 3, y + 6, fg)
    d.fill_rect(x + 3, y, 6, 7, fg)
    d.fill_rect(x + 5, y + 2, 2, 3, bg)
end

local function keycap_width(k)
    if k == "back" then return 13 end
    local g = KEY_GLYPHS[k] or k
    local chars = utf8 and utf8.len(g) or #g
    return chars * 6 + 5
end

function dl.keycap(d, x, y, k)
    local w = keycap_width(k)
    local bg = dl.c("S1")
    d.fill_round_rect(x, y, w, 12, 2, bg)
    d.draw_round_rect(x, y, w, 12, 2, dl.c("LINE"))
    if k == "back" then
        draw_backspace(d, x + 2, y + 3, dl.c("TEXT"), bg)
    else
        dl.font("mono")
        d.draw_text(x + 3, y, KEY_GLYPHS[k] or k, dl.c("TEXT"))
    end
    return w
end

node.register("dl_hint_bar", {
    measure = function(n, max_w, max_h)
        return max_w, dl.HINT_H
    end,
    draw = function(n, d, x, y, w, h)
        d.fill_rect(x, y, w, h, dl.c("INK"))
        d.draw_hline(x, y, w, dl.c("LINE"))
        local hx = x + 8
        for _, hint in ipairs(n.hints or {}) do
            local kw = dl.keycap(d, hx, y + 2, hint[1])
            hx = hx + kw + 4
            dl.font("mono")
            d.draw_text(hx, y + 2, hint[2], dl.c("MUTED"))
            hx = hx + #hint[2] * 6 + 12
        end
    end,
})

return dl
