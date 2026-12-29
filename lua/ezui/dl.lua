-- ezui.dl: drawing kit for the design language ("accent on ink").
--
-- Shared by every ezui widget and the redesigned screens. Provides:
--   * colour lookup over the theme tokens (INK, S1, S2, LINE, TEXT,
--     MUTED, AMBER, RED, ACCENT, ACCENT_DEEP, ACCENT_INK);
--   * font roles mapped onto the 1-bit firmware fonts (Ark Pixel 10/12
--     for words, Cozette 6x13 for machine data, Spleen 16x32 clock). The
--     C++ side swaps them for the Large text sizes;
--   * stepped-corner boxes and 2 px focus rings: nothing is antialiased,
--     corners are cut 1, 2 or 5 px; alpha only for dims, shadows and glass;
--   * 16x16 1-bit pixel icons (ezui.pixel_icons) blitted in one call;
--   * indicators: battery, signal bars, mesh mark, hop dots, node tiles,
--     counters, badges, keycaps;
--   * the top bar and key-hint bar, registered as node types
--     "dl_top_bar" and "dl_hint_bar".
--
-- Geometry comes from theme.M (20 px top bar + 204 content + 16 px hint
-- bar in Normal text; 26 + 20 in Large, 32 + 26 in Extra large).

local theme = require("ezui.theme")
local node  = require("ezui.node")

local dl = {}

-- Live metric accessors; theme.M changes with the text size.
setmetatable(dl, { __index = function(_, k)
    if k == "TOP_H" then return theme.M.TOP_H
    elseif k == "HINT_H" then return theme.M.HINT_H
    elseif k == "ROW_H" then return theme.M.ROW_H
    elseif k == "ROW2_H" then return theme.M.ROW2_H
    end
end })

-- ---------------------------------------------------------------------------
-- Colours
-- ---------------------------------------------------------------------------

local ALIAS = { MINT = "ACCENT", MINT_INK = "ACCENT_INK", MINT_DEEP = "ACCENT_DEEP" }

--- C.
--- @function c(name)
function dl.c(name)
    return theme.color(ALIAS[name] or name)
end

-- ---------------------------------------------------------------------------
-- Font roles
-- ---------------------------------------------------------------------------

local ROLES = {
    body   = { "ark12", "regular" },  -- labels, body, buttons
    title  = { "ark12", "bold" },     -- titles (bold = drawn twice)
    sec    = { "ark10", "regular" },  -- secondary text, dock labels
    sec_b  = { "ark10", "bold" },     -- focused dock label
    empty  = { "ark10", "bold" },     -- empty-state titles ("10 doubled")
    dialog = { "ark12", "bold" },     -- dialog titles
    mono   = { "mono", "regular" },   -- machine data (Cozette 6x13)
    clock  = { "large", "regular" },  -- Spleen 16x32
}

--- Font.
--- @function font(role)
function dl.font(role)
    local r = ROLES[role] or ROLES.body
    theme.set_font(r[1], r[2])
end

-- Keep only printable ASCII; peer-supplied names would otherwise render
-- as missing glyphs. See util.charset for the mapping policy.
dl.ascii = require("util.charset").display

--- Cozette (or Spleen 8x16 in Large text) drawn twice, 1 px apart, for
--- the 2 px "bold" strokes the counters use.
--- @function mono_bold(d, x, y, s, color)
function dl.mono_bold(d, x, y, s, color)
    d.draw_text(x, y, s, color)
    d.draw_text(x + 1, y, s, color)
end

-- Cozette has a few non-ASCII glyphs (middle dot, minus, ellipsis...);
-- Spleen 8x16, the Large text mono font, has none. Map them to ASCII
-- while Large text is active.
local LARGE_MONO_SUBS = {
    ["\u{00B7}"] = "|", ["\u{2212}"] = "-", ["\u{2026}"] = "...",
    ["\u{2014}"] = "-", ["\u{2019}"] = "'", ["\u{00D7}"] = "x",
    ["\u{2039}"] = "<", ["\u{203A}"] = ">",
}
--- Join inline metadata parts with " | ", skipping nil and empty parts:
--- dl.meta("Repeater", "5 min ago", nil) -> "Repeater | 5 min ago".
--- @function meta(...)
function dl.meta(...)
    local out = {}
    for i = 1, select("#", ...) do
        local v = select(i, ...)
        if v ~= nil and v ~= "" then out[#out + 1] = tostring(v) end
    end
    return table.concat(out, " | ")
end

--- Mono text.
--- @function mono_text(s)
function dl.mono_text(s)
    if theme.text_size == "normal" then return s end
    for k, v in pairs(LARGE_MONO_SUBS) do s = s:gsub(k, v) end
    return s
end

--- Width of a mono string in the active size.
--- @function mono_w(s)
function dl.mono_w(s)
    dl.font("mono")
    return theme.text_width(s)
end

-- ---------------------------------------------------------------------------
-- Stepped boxes
-- ---------------------------------------------------------------------------

-- Per-row insets for each corner cut, from the top (or bottom) edge.
local CUTS = {
    [1] = { 1 },
    [2] = { 2, 1 },
    [5] = { 5, 3, 2, 1, 1 },
}

local function cut_for(r)
    if not r or r <= 0 then return nil end
    if r >= 5 then return CUTS[5] end
    if r >= 2 then return CUTS[2] end
    return CUTS[1]
end

--- Filled box with stepped corners. `r` is 0, 1, 2 or 5.
--- With `alpha` (0-255) the box is blended over what is already drawn
--- (`ez.display.fill_rect_alpha`); without it, it is a solid fill.
--- @function box(d, x, y, w, h, r, color, alpha)
function dl.box(d, x, y, w, h, r, color, alpha)
    local fill = d.fill_rect
    if alpha and alpha < 255 then
        local fa = d.fill_rect_alpha
        fill = function(fx, fy, fw, fh, c) fa(fx, fy, fw, fh, c, alpha) end
    end
    local cut = cut_for(r)
    if not cut or w < 12 or h < 12 then
        if cut and (w < 6 or h < 6) then cut = CUTS[1] end
        if not cut then fill(x, y, w, h, color); return end
    end
    local n = #cut
    if h < n * 2 then n = h // 2 end
    for i = 1, n do
        local inset = cut[i]
        fill(x + inset, y + i - 1, w - inset * 2, 1, color)
        fill(x + inset, y + h - i, w - inset * 2, 1, color)
    end
    fill(x, y + n, w, h - n * 2, color)
end

--- Mix two RGB565 colours: t = 0 gives `a`, t = 1 gives `b`.
--- @function mix(a, b, t)
function dl.mix(a, b, t)
    local ar, ag, ab = (a >> 11) & 31, (a >> 5) & 63, a & 31
    local br, bg, bb = (b >> 11) & 31, (b >> 5) & 63, b & 31
    local r = math.floor(ar + (br - ar) * t + 0.5)
    local g = math.floor(ag + (bg - ag) * t + 0.5)
    local bl = math.floor(ab + (bb - ab) * t + 0.5)
    return (r << 11) | (g << 5) | bl
end

--- Soft drop shadow under a box: `size` stacked translucent black boxes,
--- each 1 px further out and wider. `up` casts it upward (bottom sheets).
--- Draw it before the box.
--- `alpha` is per layer (default 40); layers stack near the box.
--- @function shadow(d, x, y, w, h, r, size, up, alpha)
function dl.shadow(d, x, y, w, h, r, size, up, alpha)
    size = size or 3
    local dir = up and -1 or 1
    for i = size, 1, -1 do
        dl.box(d, x - (i // 2), y + i * dir, w + (i // 2) * 2, h, r, 0x0000, alpha or 40)
    end
end

--- Vertical gradient box from `top` to `bottom` colour (solid, no alpha).
--- @function vgrad(d, x, y, w, h, r, top, bottom)
function dl.vgrad(d, x, y, w, h, r, top, bottom)
    local cut = cut_for(r)
    local n = cut and #cut or 0
    if h < n * 2 then n = h // 2 end
    for i = 0, h - 1 do
        local c = dl.mix(top, bottom, h > 1 and i / (h - 1) or 0)
        local m = 0
        if i < n then m = cut[i + 1] elseif i >= h - n then m = cut[h - i] end
        d.fill_rect(x + m, y + i, w - m * 2, 1, c)
    end
end

--- Translucent vertical fade: `color` blended at `a_top` on the first row
--- to `a_bottom` on the last.
--- @function vfade(d, x, y, w, h, color, a_top, a_bottom)
function dl.vfade(d, x, y, w, h, color, a_top, a_bottom)
    local fa = d.fill_rect_alpha
    for i = 0, h - 1 do
        local t = h > 1 and i / (h - 1) or 0
        fa(x, y + i, w, 1, color, math.floor(a_top + (a_bottom - a_top) * t + 0.5))
    end
end

-- Per-row inset of a dl.box outline (same rules dl.box applies), as a
-- function of the row index 0..h-1.
local function box_insets(w, h, r)
    local cut = cut_for(r)
    if cut and (w < 12 or h < 12) and (w < 6 or h < 6) then cut = CUTS[1] end
    local n = cut and #cut or 0
    if h < n * 2 then n = h // 2 end
    return function(i)
        if i < n then return cut[i + 1] end
        if i >= h - n then return cut[h - i] end
        return 0
    end
end

--- Stepped outline of thickness `t` (1 or 2): outer box in `color`,
--- interior in `fill`. The interior is the outer shape eroded by `t` px
--- (4-connected), so every corner step keeps a `t` px border in `color`;
--- insetting a second stepped box by `t` instead left the 5 px corner
--- with rows where the fill touched the background.
--- @function ring(d, x, y, w, h, r, color, fill, t)
function dl.ring(d, x, y, w, h, r, color, fill, t)
    t = t or 2
    dl.box(d, x, y, w, h, r, color)
    local inset = box_insets(w, h, r)
    local i = t
    while i < h - t do
        local m = 0
        for k = -t, t do
            local o = inset(i + k) - math.abs(k)
            if o > m then m = o end
        end
        -- Merge the run of plain middle rows into one rect.
        local j = i
        if m == 0 then
            while j + 1 < h - t do
                local mm = 0
                for k = -t, t do
                    local o = inset(j + 1 + k) - math.abs(k)
                    if o > mm then mm = o end
                end
                if mm ~= 0 then break end
                j = j + 1
            end
        end
        local ix = m + t
        if w - ix * 2 > 0 then
            d.fill_rect(x + ix, y + i, w - ix * 2, j - i + 1, fill)
        end
        i = j + 1
    end
end

--- Fill a surface (bubble, tab, card) that must stand apart from what is
--- under it. Themes that define an EDGE token (light) get a 1 px EDGE
--- outline, because their surface fills are too close in luminance to
--- separate on their own; themes without one (dark) get a plain box.
--- @function surface(d, x, y, w, h, r, fill)
function dl.surface(d, x, y, w, h, r, fill)
    local edge = theme.colors().EDGE
    if edge then
        dl.ring(d, x, y, w, h, r, edge, fill, 1)
    else
        dl.box(d, x, y, w, h, r, fill)
    end
end

--- Unfocused input control (button, text field, dropdown header): `fill`
--- (default S1) inside a 1 px CONTROL edge, which reaches 3:1 against
--- INK, S1 and S2 in every theme so the control is visible before it
--- takes focus (issue #511).
--- @function control(d, x, y, w, h, r, fill)
function dl.control(d, x, y, w, h, r, fill)
    dl.ring(d, x, y, w, h, r or 2, dl.c("CONTROL"), fill or dl.c("S1"), 1)
end

--- The one focus style: raised fill (S2) plus a 2 px accent ring.
--- @function focus_box(d, x, y, w, h, r)
function dl.focus_box(d, x, y, w, h, r)
    dl.ring(d, x, y, w, h, r or 2, dl.c("ACCENT"), dl.c("S2"), 2)
end

--- Dim a region with a translucent black backdrop (dialogs and sheets).
--- @function dim(d, x, y, w, h, alpha)
--- @param alpha  opacity 0-255, default 150
function dl.dim(d, x, y, w, h, alpha)
    d.fill_rect_alpha(x, y, w, h, 0x0000, alpha or 150)
end

-- ---------------------------------------------------------------------------
-- Pixel icons
-- ---------------------------------------------------------------------------

local icon_data = nil

-- Names used by screens, the retired PNG set and the earlier
-- solid set, mapped onto the drawn icons (board set plus
-- tools/icons/pixel_icons_drawn.txt).
local icon24_data
local ICON_ALIAS = {
    message = "msg", messages = "msg", messages20 = "msg", mail = "msg",
    chat = "msg",
    users = "ppl", contacts = "ppl", contacts20 = "ppl", people = "ppl",
    globe = "map", pin = "map", pin20 = "map",
    grid16 = "grid", grid20 = "grid", layers = "grid", more_horiz = "grid",
    circle_dot = "ball",
    paintbrush = "paint", square_pen = "pen", edit = "pen",
    terminal = "terminal", keyboard = "kbd",
    monitor = "monitor", display = "monitor", wallpaper = "image",
    settings = "gear", accessibility = "acc",
    radio_tower = "tower", navigation = "nav",
    cloud_upload = "upload", rotate_cw = "rotate", rotate_ccw = "rotate",
    games = "gamepad", text = "file_text", music = "audio", photo = "image",
    store = "package", packages = "package", node = "home", battery = "power",
    gps_track = "nav", tetris = "blocks", minesweeper = "bomb",
    solitaire = "spade", breakout = "ball", shooter = "rocket",
    wasteland = "skull", logs = "log",
}

--- Resolve an icon name to its bitmap, or nil.
--- @function icon_bits(name)
function dl.icon_bits(name)
    icon_data = icon_data or require("ezui.pixel_icons")
    if type(name) ~= "string" then return nil end
    return icon_data[name] or icon_data[ICON_ALIAS[name] or ""]
end

--- Has icon.
--- @function has_icon(name)
function dl.has_icon(name)
    return dl.icon_bits(name) ~= nil
end

--- Draw icon `name` (16x16) with its top-left at (x, y) in `fg`. The
--- background is left untouched (the `bg` argument is accepted for the
--- older signature and ignored). Returns 16, or nil for unknown names.
--- @function icon(d, name, x, y, fg, bg)
function dl.icon(d, name, x, y, fg, bg)
    if type(bg) == "table" and bg.size == 24 then
        return dl.icon24(d, name, x, y, fg)
    end
    local bits = dl.icon_bits(name)
    if not bits then return nil end
    d.draw_bitmap_1bit(x, y, 16, 16, bits, 1, fg)
    return 16
end

--- Draw the 24x24 variant of icon `name` (Desktop dock tiles) with its
--- top-left at (x, y). Only names in tools/icons/pixel_icons24.json exist;
--- anything else falls back to the 16x16 icon centred in the 24 px box.
--- Also reachable as dl.icon(d, name, x, y, fg, {size = 24}).
--- @function icon24(d, name, x, y, fg)
function dl.icon24(d, name, x, y, fg)
    icon24_data = icon24_data or require("ezui.pixel_icons24")
    local key = icon24_data[name] and name or ICON_ALIAS[name]
    local bits = key and icon24_data[key]
    if bits then
        d.draw_bitmap_1bit(x, y, 24, 24, bits, 1, fg)
        return 24
    end
    if dl.icon(d, name, x + 4, y + 4, fg) then return 24 end
    return nil
end

--- Icon on a square tile (20 px, 28 px in Large text). `focused` uses the
--- accent fill with the accent ink, otherwise S2 with an accent glyph.
--- @function icon_tile(d, name, x, y, focused, size)
function dl.icon_tile(d, name, x, y, focused, size)
    size = size or theme.M.TILE
    local fill = focused and dl.c("ACCENT") or dl.c("S2")
    dl.box(d, x, y, size, size, 2, fill)
    local off = (size - 16) // 2
    dl.icon(d, name, x + off, y + off,
        focused and dl.c("ACCENT_INK") or dl.c("ACCENT"))
end

-- ---------------------------------------------------------------------------
-- Indicators
-- ---------------------------------------------------------------------------

--- Outlined battery, 18 x 8 including the nub. Fill is accent normally,
--- amber at or below 20 %, red at or below 10 %.
--- @function battery(d, x, y, pct)
function dl.battery(d, x, y, pct)
    local line = dl.c("MUTED")
    d.draw_rect(x, y, 16, 8, line)
    d.fill_rect(x + 16, y + 2, 2, 4, line)
    if pct then
        local fill = dl.c("ACCENT")
        if pct <= 10 then fill = dl.c("RED")
        elseif pct <= 20 then fill = dl.c("AMBER") end
        local w = math.floor(12 * math.max(0, math.min(100, pct)) / 100 + 0.5)
        if w > 0 then d.fill_rect(x + 2, y + 2, w, 4, fill) end
    end
    return 18
end

--- Three rising 2 px bars, 10 px wide. `bars` 0..3.
--- @function bars(d, x, y_bottom, bars)
function dl.bars(d, x, y_bottom, bars)
    for i = 1, 3 do
        local h = 2 + i * 3
        d.fill_rect(x + (i - 1) * 4, y_bottom - h, 2, h,
            i <= (bars or 0) and dl.c("TEXT") or dl.c("LINE"))
    end
    return 10
end

--- Wi-Fi glyph, 14 x 10 px: dot plus two stepped arcs (2 px strokes).
--- `level` 1..3 lights the dot, middle arc and outer arc in TEXT (rest in
--- LINE); level 0 (connecting) draws everything in MUTED.
--- @function wifi(d, x, y, level)
function dl.wifi(d, x, y, level)
    local function col(n)
        if level == 0 then return dl.c("MUTED") end
        return level >= n and dl.c("TEXT") or dl.c("LINE")
    end
    local c3, c2, c1 = col(3), col(2), col(1)
    d.fill_rect(x + 3, y, 8, 2, c3)
    d.fill_rect(x + 1, y + 2, 2, 2, c3)
    d.fill_rect(x + 11, y + 2, 2, 2, c3)
    d.fill_rect(x + 4, y + 4, 6, 2, c2)
    d.fill_rect(x + 3, y + 5, 1, 1, c2)
    d.fill_rect(x + 10, y + 5, 1, 1, c2)
    d.fill_rect(x + 6, y + 8, 2, 2, c1)
    return 14
end

--- Mesh mark: 6 x 6 accent square.
--- @function mesh_mark(d, x, y)
function dl.mesh_mark(d, x, y)
    d.fill_rect(x, y, 6, 6, dl.c("ACCENT"))
    return 6
end

--- Hop legend: three 4 px squares, the first `hops` in accent and the
--- rest in LINE (all grey = heard directly). Returns the width.
--- @function hops(d, x, y, hops)
function dl.hops(d, x, y, hops)
    for i = 1, 3 do
        d.fill_rect(x + (i - 1) * 6, y, 4, 4,
            i <= (hops or 0) and dl.c("ACCENT") or dl.c("LINE"))
    end
    return 16
end

--- Node tile: first three characters of a node ID on S2 (amber = own node).
--- @function node_tile(d, x, y, id, own)
function dl.node_tile(d, x, y, id, own)
    local size = theme.M.TILE + 2
    dl.box(d, x, y, size + 4, size, 2, own and dl.c("AMBER") or dl.c("S2"))
    dl.font("mono")
    local s = dl.ascii(id):sub(1, 3):upper()
    local tw = theme.text_width(s)
    d.draw_text(x + (size + 4 - tw) // 2, y + (size - theme.font_height()) // 2,
        s, own and dl.c("INK") or dl.c("TEXT"))
    return size + 4
end

--- Badge: a short status word in mono capitals on a 1 px outline.
--- `tone` is "accent" (default), "amber", "red" or "muted".
--- @function badge(d, x, y, word, tone)
function dl.badge(d, x, y, word, tone)
    local col = ({ amber = "AMBER", red = "RED", muted = "MUTED" })[tone] or "ACCENT"
    col = dl.c(col)
    dl.font("mono")
    local s = dl.ascii(word):upper()
    local w = theme.text_width(s) + 6
    local h = theme.font_height() + 1
    dl.box(d, x, y, w, h, 1, col)
    dl.box(d, x + 1, y + 1, w - 2, h - 2, 0, dl.c("INK"))
    d.draw_text(x + 3, y + 1, s, col)
    return w
end

--- Counter pill: numbers only, 1..99 then "99+". `quiet` uses grey digits
--- instead of accent. `fill` is the pill colour (S2 by default). With
--- `cutout` a 2 px ring in that colour is drawn first so the pill reads
--- as cut out of the tile it overlaps. Returns its width.
--- @function counter_width(n)
function dl.counter_width(n)
    local s = n > 99 and "99+" or tostring(n)
    dl.font("mono")
    return theme.text_width(s) + 1 + 6, s
end

--- Counter.
--- @function counter(d, x, y, n, opts)
function dl.counter(d, x, y, n, opts)
    opts = opts or {}
    local w, s = dl.counter_width(n)
    local h = theme.M.COUNTER_H
    if opts.cutout then
        dl.box(d, x - 2, y - 2, w + 4, h + 4, 2, opts.cutout)
    end
    dl.box(d, x, y, w, h, 2, opts.fill or dl.c("S2"))
    dl.font("mono")
    dl.mono_bold(d, x + 3, y + (h - theme.font_height()) // 2, s,
        opts.quiet and dl.c("MUTED") or dl.c("ACCENT"))
    return w
end

--- Section label: mono capitals in the accent, optional count after it.
--- @function section_label(d, x, y, text, count)
function dl.section_label(d, x, y, text, count)
    dl.font("mono")
    local s = dl.ascii(text):upper()
    d.draw_text(x, y, s, dl.c("ACCENT"))
    if count then
        d.draw_text(x + theme.text_width(s) + 6, y, tostring(count), dl.c("MUTED"))
    end
end

--- Chevron ">" for navigating rows: 3 x 5 px, 2 px stroke.
--- @function chevron(d, x, y, color)
function dl.chevron(d, x, y, color)
    for i = 0, 2 do
        d.fill_rect(x + i, y + i, 2, 1, color)
        d.fill_rect(x + i, y + 4 - i, 2, 1, color)
    end
end

--- Back chevron "<" (5 x 9, 2 px stroke).
--- @function back_chevron(d, x, y, color)
function dl.back_chevron(d, x, y, color)
    for i = 0, 4 do
        d.fill_rect(x + 4 - i, y + i, 2, 1, color)
        d.fill_rect(x + 4 - i, y + 8 - i, 2, 1, color)
    end
end

-- ---------------------------------------------------------------------------
-- Keycaps. Keys: "enter", "back", "lr" (trackball left/right), "ud", or
-- any short string drawn as-is (e.g. "M", "Alt+S"). Symbols are drawn as
-- pixel shapes so they read the same in Cozette and Spleen.
-- ---------------------------------------------------------------------------

local SYMBOL_W = { enter = 7, back = 9, lr = 11, ud = 11 }

local function draw_symbol(d, k, x, y, fg, bg)
    if k == "enter" then
        -- Return arrow: stem down the right, shaft left, 3-step head.
        d.fill_rect(x + 5, y, 2, 6, fg)
        d.fill_rect(x + 2, y + 4, 4, 2, fg)
        d.fill_rect(x + 1, y + 3, 1, 4, fg)
        d.fill_rect(x, y + 4, 1, 2, fg)
    elseif k == "back" then
        -- Backspace: arrow-tipped tab with a 2 px gap cut out.
        d.fill_triangle(x, y + 3, x + 3, y, x + 3, y + 6, fg)
        d.fill_rect(x + 3, y, 6, 7, fg)
        d.fill_rect(x + 5, y + 2, 2, 3, bg)
    elseif k == "lr" then
        d.fill_triangle(x, y + 3, x + 3, y, x + 3, y + 6, fg)
        d.fill_triangle(x + 10, y + 3, x + 7, y, x + 7, y + 6, fg)
    elseif k == "ud" then
        d.fill_triangle(x + 2, y, x, y + 3, x + 4, y + 3, fg)
        d.fill_triangle(x + 8, y + 6, x + 6, y + 3, x + 10, y + 3, fg)
    end
end

--- Keycap width.
--- @function keycap_width(k)
--- Letter keycaps are drawn in lowercase with 3 px of padding on each
--- side; symbol keys (enter, lr, ud, ...) keep their fixed width.
function dl.keycap_width(k)
    if SYMBOL_W[k] then return SYMBOL_W[k] + 6 end
    dl.font("mono")
    return theme.text_width(k:lower()) + 6
end

--- Keycap.
--- @function keycap(d, x, y, k)
function dl.keycap(d, x, y, k)
    local w = dl.keycap_width(k)
    local h = theme.M.KEYCAP_H
    local bg = dl.c("S1")
    dl.ring(d, x, y, w, h, 1, dl.c("LINE"), bg, 1)
    if SYMBOL_W[k] then
        draw_symbol(d, k, x + 3, y + (h - 7) // 2, dl.c("TEXT"), bg)
    else
        -- Lowercase label, centred horizontally in the box.
        dl.font("mono")
        local label = k:lower()
        local tw = theme.text_width(label)
        d.draw_text(x + (w - tw) // 2, y + (h - theme.font_height()) // 2,
            label, dl.c("TEXT"))
    end
    return w
end

-- ---------------------------------------------------------------------------
-- Top bar: left = back chevron + title, or a muted mono label; right =
-- mesh count, Wi-Fi bars, battery, clock. Drawn by the screen manager for
-- every screen and available as node type "dl_top_bar".
-- ---------------------------------------------------------------------------

-- In-memory node cap (MeshCore::kInMemoryCap in src/mesh/meshcore.h).
local NODE_CAP = 128

--- Draw top bar.
--- @function draw_top_bar(d, x, y, w, h, n, st)
function dl.draw_top_bar(d, x, y, w, h, n, st)
    st = st or require("ezui.screen").status
    if n.glass then
        -- See-through over the Desktop wallpaper: mostly opaque at the top
        -- edge, fading so contour lines run under the bar.
        dl.vfade(d, x, y, w, h, dl.c("INK"), 235, 140)
    else
        d.fill_rect(x, y, w, h, dl.c("INK"))
    end
    if not n.no_line then
        d.fill_rect(x, y + h - 1, w, 1, dl.c("LINE"))
    end
    -- Normal text: Cozette mono. Large text: mono steps up to Spleen 8x16,
    -- which is heavier than the bar's title, so the right cluster uses the
    -- word font instead (Ark Pixel digits are tabular, the clock does not
    -- jitter).
    dl.font(theme.text_size ~= "normal" and "body" or "mono")
    local fh = theme.font_height()
    local ty = y + (h - 1 - fh) // 2
    local mid = y + (h - 1) // 2

    -- Right cluster, right to left.
    local rx = x + w - 8
    -- "More" (kebab) icon at the far right when the screen defines an
    -- actions menu. It is the touch door to the Alt+M sheet: the touch
    -- bridge reads n._more_x and treats a tap from there to the right
    -- edge as Alt+M (ezui.touch_input, issue #548).
    n._more_x = nil
    if n.more then
        rx = x + w - 2 - 16
        dl.icon(d, "more", rx, mid - 7, dl.c("ACCENT"))
        n._more_x = rx - 4
        rx = rx - 4
    end
    if st.time then
        local tw = theme.text_width(st.time)
        rx = rx - tw
        d.draw_text(rx, ty, st.time, dl.c("TEXT"))
        rx = rx - 6
    end
    if st.battery then
        if st.charging then
            rx = rx - 6
            d.draw_text(rx, ty, "+", dl.c("ACCENT"))
            rx = rx - 1
        end
        rx = rx - 18
        dl.battery(d, rx, mid - 4, st.battery)
        rx = rx - 6
    end
    if st.live_tag then
        rx = rx - theme.text_width(st.live_tag)
        d.draw_text(rx, ty, st.live_tag, dl.c("AMBER"))
        rx = rx - 6
    end
    if st.gps_state then
        -- GPS receiver powered: accent with a fix, muted while searching
        -- (searching is the normal state indoors, not a warning; amber is
        -- kept for the low-power tag and real warnings).
        rx = rx - theme.text_width("GPS")
        d.draw_text(rx, ty, "GPS", dl.c(st.gps_state == "fix" and "ACCENT" or "MUTED"))
        rx = rx - 6
    end
    if n.power_tag or st.power_tag then
        local s = n.power_tag or st.power_tag
        rx = rx - theme.text_width(s)
        d.draw_text(rx, ty, s, dl.c("AMBER"))
        rx = rx - 6
    end
    if st.wifi_bars then
        rx = rx - 14
        dl.wifi(d, rx, mid - 5, st.wifi_bars)
        rx = rx - 6
    end
    local mesh = n.mesh_count or n.mesh_nodes
    if mesh then
        -- The node store keeps at most NODE_CAP nodes, so a full store
        -- means "at least that many": show "128+".
        local s = tostring(mesh)
        if tonumber(mesh) and tonumber(mesh) >= NODE_CAP then s = NODE_CAP .. "+" end
        rx = rx - theme.text_width(s)
        d.draw_text(rx, ty, s, dl.c("TEXT"))
        rx = rx - 2 - 6
        dl.mesh_mark(d, rx, mid - 3)
        rx = rx - 6
    end
    if n.input_tag or st.input_tag then
        local s = n.input_tag or st.input_tag
        rx = rx - theme.text_width(s)
        d.draw_text(rx, ty, s, dl.c("TEXT"))
        rx = rx - 6
    end
    if require("ezui.async").is_busy() then
        -- Busy: a single accent square blinking at 2 Hz.
        rx = rx - 6
        if (ez.system.millis() // 250) % 2 == 0 then
            d.fill_rect(rx, mid - 2, 4, 4, dl.c("ACCENT"))
        end
        rx = rx - 4
        require("ezui.screen").invalidate()
    end

    -- Left side.
    local lx = x + 8
    if st.radio_ok == false then
        d.draw_text(lx, ty, "!RF", dl.c("RED"))
        lx = lx + theme.text_width("!RF") + 6
    end
    local back_x0 = x
    if n.back then
        dl.back_chevron(d, lx, mid - 4, dl.c("ACCENT"))
        lx = lx + 11
    end
    if n.title and n.title ~= "" then
        dl.font("title")
        local tfh = theme.font_height()
        local title = dl.ascii(n.title)
        if theme.text_width(title) > rx - lx - 4 then
            title = require("ezui.text").truncate(title, rx - lx - 4)
        end
        d.draw_text(lx, y + (h - 1 - tfh) // 2, title, dl.c("TEXT"))
        lx = lx + theme.text_width(title)
    elseif n.label then
        dl.font("mono")
        local s = dl.ascii(n.label)
        while #s > 0 and theme.text_width(s) > rx - lx - 4 do s = s:sub(1, -2) end
        d.draw_text(lx, ty, s, dl.c("MUTED"))
    end
    -- Width of the back chevron + title, read by the touch bridge so a
    -- tap there acts as Back (ezui.touch_input).
    n._back_w = n.back and (lx - back_x0 + 8) or nil
end

node.register("dl_top_bar", {
    measure = function(n, max_w, max_h)
        return max_w, theme.M.TOP_H
    end,
    draw = function(n, d, x, y, w, h)
        dl.draw_top_bar(d, x, y, w, h, n)
        -- Only a bar at the top-left corner can be the screen's back
        -- target (touch_input hit-tests from (0, 0)).
        if n._back_w and x == 0 and y == 0 then
            require("ezui.screen").note_tree_back(n._back_w, y + h)
        end
    end,
})

-- ---------------------------------------------------------------------------
-- Hint bar: boxed keycaps followed by what the key does.
-- `hints` is a list of { key, label } pairs.
-- ---------------------------------------------------------------------------

local hints_mod = require("ezui.hints")

local HINT_MEASURE = {
    key = function(k) return dl.keycap_width(k) end,
    text = function(s) dl.font("mono"); return theme.text_width(s) end,
}

--- Hints the bar would show for `hints` on the active screen: the
--- focused widget's hints merged in front of the screen's (#500), plus
--- "Alt+M more" when the screen has a menu. `context = false` on the
--- hint bar node skips the focus merge.
--- @function resolve_hints(hints, context)
function dl.resolve_hints(hints, context)
    local scr = package.loaded["ezui.screen"]
    local focus = package.loaded["ezui.focus"]
    local list = hints or {}
    if context ~= false and focus and focus.current then
        list = hints_mod.merge(
            hints_mod.widget_hints(focus.current(), focus.editing), list)
    end
    local has_menu = scr and scr.has_menu and scr.has_menu(scr.peek()) or false
    return hints_mod.prepare(list, has_menu)
end

--- Draw hint bar.
--- @function draw_hint_bar(d, x, y, w, h, hints, glass, context)
--- `glass` fades the bar in from the wallpaper (Desktop only). Hints
--- that do not fit are shortened, then moved into the Alt+M menu
--- (dl._hint_overflow, read by screen.open_menu); Back always stays.
function dl.draw_hint_bar(d, x, y, w, h, hints, glass, context)
    if glass then
        dl.vfade(d, x, y, w, h, dl.c("INK"), 140, 235)
    else
        d.fill_rect(x, y, w, h, dl.c("INK"))
        d.fill_rect(x, y, w, 1, dl.c("LINE"))
    end
    local shown, overflow = hints_mod.fit(dl.resolve_hints(hints, context),
        w, HINT_MEASURE)
    for _, o in ipairs(overflow) do dl._hint_overflow[#dl._hint_overflow + 1] = o end
    local hx = x + hints_mod.LEFT
    local ky = y + 1 + (h - 1 - theme.M.KEYCAP_H) // 2
    local hits = dl._hint_hits
    for _, hint in ipairs(shown) do
        local kw = dl.keycap_width(hint[1])
        dl.font("mono")
        local label = hint[2] or ""
        local lw = label ~= "" and theme.text_width(label) or 0
        dl.keycap(d, hx, ky, hint[1])
        -- Tap target: keycap plus label, the full bar height. Read by
        -- ezui.touch_input, which injects the hint's key (#547).
        hits[#hits + 1] = { x0 = hx - 4, x1 = hx + kw + 4 + lw + 6,
                            y0 = y, y1 = y + h, key = hint[1] }
        hx = hx + kw + hints_mod.KEY_GAP
        if label ~= "" then
            dl.font("mono")
            d.draw_text(hx, y + 1 + (h - 1 - theme.font_height()) // 2,
                label, dl.c("MUTED"))
        end
        hx = hx + lw + hints_mod.GAP
    end
end

--- Hint bar on the bottom edge of the area (x, y, w, h), for custom-drawn
--- and fullscreen screens that do not use a node tree. Returns the bar's
--- top y, so callers can keep their content above it.
--- @function draw_bottom_hints(d, x, y, w, h, hints, glass)
function dl.draw_bottom_hints(d, x, y, w, h, hints, glass)
    local bh = theme.M.HINT_H
    local by = y + h - bh
    dl.draw_hint_bar(d, x, by, w, bh, hints, glass)
    return by
end

--- Tap targets of the hint bars drawn this frame. The screen manager
--- clears it before drawing a frame; the sheet clears it after drawing
--- the dimmed screen underneath so only live hints stay tappable.
dl._hint_hits = {}
--- Hints dropped from this frame's hint bars for lack of room; the
--- Alt+M menu lists them (screen.open_menu). Cleared with _hint_hits.
dl._hint_overflow = {}

node.register("dl_hint_bar", {
    measure = function(n, max_w, max_h)
        return max_w, theme.M.HINT_H
    end,
    draw = function(n, d, x, y, w, h)
        dl.draw_hint_bar(d, x, y, w, h, n.hints, n.glass, n.context)
    end,
})

return dl
