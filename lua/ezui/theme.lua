-- ezui.theme: Color palettes, semantic tokens, font sizes
-- Provides a single source of truth for all visual styling.

local theme = {}

-- Active palette (mutable, swapped by set_theme)
local palette = {}

-- 24-bit hex -> RGB565, computed once at load. The design boards give
-- colours as 24-bit hex; the panel shows RGB565.
local function c565(hex)
    local r, g, b = (hex >> 16) & 0xFF, (hex >> 8) & 0xFF, hex & 0xFF
    return ((r >> 3) << 11) | ((g >> 2) << 5) | (b >> 3)
end
theme.hex565 = c565

-- Built-in palettes. The design language is dark-first ("accent on ink"):
-- INK background, S1/S2 surfaces, LINE dividers, TEXT/MUTED text, AMBER
-- warnings, RED destructive. ACCENT, ACCENT_DEEP and ACCENT_INK (text drawn
-- on the accent) are filled in by theme.apply_accent. The older token names
-- (BG, SURFACE, BORDER, ...) are aliases so every existing screen follows
-- the new colours without per-screen edits.
local function dark_palette()
    local INK, S1, S2, LINE = c565(0x0A0E10), c565(0x11181B), c565(0x1A2428), c565(0x2B383E)
    local TEXT, MUTED = c565(0xE6F0EC), c565(0x97AAA4)
    local AMBER, RED = c565(0xFFB454), c565(0xFF7A6B)
    return {
        CONTROL = c565(0x5F7379),
        INK = INK, S1 = S1, S2 = S2, LINE = LINE, MUTED = MUTED,
        AMBER = AMBER, RED = RED,
        BG = INK, SURFACE = S1, SURFACE_ALT = S2, BORDER = LINE,
        TEXT = TEXT, TEXT_SEC = c565(0xC3D0CB), TEXT_MUTED = MUTED,
        WARNING = AMBER, ERROR = RED,
        SCROLLBAR = LINE, SCROLLBAR_T = MUTED, STATUS_BG = INK,
        DESK_PANEL = S1, DESK_BORDER = LINE, DESK_TEXT = TEXT,
        DESK_MUTED = MUTED, DESK_HINT = INK,
    }
end

-- Light is not part of the design boards; it keeps the same token set
-- with inverted surfaces and uses a per-preset light shade as the accent
-- so it reads on white (see ACCENT_PRESETS). On light surfaces the fill
-- steps between INK, S1 and S2 are too small to separate a bubble or a
-- tab from what is under it, so light also defines EDGE: a 1 px outline
-- (>= 3:1 on INK and S1) that widgets draw around those surfaces. Dark
-- has no EDGE and keeps the design's borderless look.
-- Every text token reaches 4.5:1 on INK, S1 and S2; tools/tests/
-- theme_contrast.lua enforces the ratios.
-- Both palettes define CONTROL, the 1 px edge of an unfocused button,
-- field or dropdown (dl.control). It reaches 3:1 on INK, S1 and S2 (WCAG
-- 1.4.11 for control boundaries, issue #511), so a control reads on a
-- page or inside a card. LINE stays the quieter row divider.
local function light_palette()
    local INK, S1, S2, LINE = c565(0xF4F7F6), c565(0xFFFFFF), c565(0xDDE5E2), c565(0x7F8E89)
    local TEXT, MUTED = c565(0x1A2428), c565(0x4A5A56)
    local AMBER, RED = c565(0x8F5500), c565(0xB02E22)
    return {
        EDGE = LINE,
        CONTROL = c565(0x75847F),
        INK = INK, S1 = S1, S2 = S2, LINE = LINE, MUTED = MUTED,
        AMBER = AMBER, RED = RED,
        BG = INK, SURFACE = S1, SURFACE_ALT = S2, BORDER = LINE,
        TEXT = TEXT, TEXT_SEC = c565(0x2E3B40), TEXT_MUTED = MUTED,
        WARNING = AMBER, ERROR = RED,
        SCROLLBAR = LINE, SCROLLBAR_T = MUTED, STATUS_BG = INK,
        DESK_PANEL = S1, DESK_BORDER = LINE, DESK_TEXT = TEXT,
        DESK_MUTED = MUTED, DESK_HINT = INK,
    }
end

local palettes = { dark = dark_palette(), light = light_palette() }

-- Font size names mapped to display API values
local FONTS = {
    tiny   = "tiny",
    small  = "small",
    medium = "medium",
    large  = "large",
}

-- Standard spacing constants (pixels)
theme.SPACING = {
    xs = 2,
    sm = 4,
    md = 8,
    lg = 12,
    xl = 16,
}

-- Screen geometry: the panel size as the display driver reports it
-- (320x240 on the T-Deck; the simulator's --size can change it).
local disp = ez and ez.display
theme.SCREEN_W = disp and disp.get_width and disp.get_width() or 320
theme.SCREEN_H = disp and disp.get_height and disp.get_height() or 240

--- Size class of the panel, from its width: "compact" below 300 px
--- (Cardputer 240x135), "wide" from 400 px (T-LoRa Pager 480x222) and
--- "normal" in between (T-Deck 320x240). Layout code that needs more than
--- SCREEN_W/H arithmetic (fewer columns, smaller margins) branches on this
--- or on the matching theme.M fields instead of on pixel sizes.
--- @function size_class(w)
function theme.size_class(w)
    w = w or theme.SCREEN_W
    if w < 300 then return "compact" end
    if w >= 400 then return "wide" end
    return "normal"
end

-- Per size-class layout metrics merged into theme.M. "normal" holds the
-- values the T-Deck layouts were drawn with, so 320x240 is unchanged.
--   MARGIN   outer horizontal margin of page content
--   DOCK_SLOT width of one Desktop dock tile slot (tile + label)
--   KEY_GAP  gap between calculator-style key grids
theme.SIZE_METRICS = {
    compact = { MARGIN = 6,  DOCK_SLOT = 52, KEY_GAP = 2 },
    normal  = { MARGIN = 12, DOCK_SLOT = 60, KEY_GAP = 4 },
    wide    = { MARGIN = 16, DOCK_SLOT = 72, KEY_GAP = 4 },
}

theme.STATUS_H = 20    -- Top bar height (design: 20 px; 26 px in Large text)
theme.TITLE_H  = 0     -- Legacy sub-bar; the back chevron now lives in the top bar

-- Map tile palettes. Tiles store 3-bit semantic indices (0..7 = Land, Water,
-- Park, Building, RoadMinor, RoadMajor, Highway, Railway); the renderer maps
-- them to colors via `tiles` (1-indexed RGB565 array passed to
-- draw_indexed_bitmap). Label inks travel with the palette so the map_view
-- widget doesn't have to second-guess background luminance per theme.
local MAP_PALETTES = {
    light = {
        tiles = {
            0xFFFF,  -- 1: Land    — white
            0xA69E,  -- 2: Water   — light blue
            0xCF39,  -- 3: Park    — light green
            0xD69A,  -- 4: Building— light gray
            0x8C51,  -- 5: RoadMinor — medium gray
            0x630C,  -- 6: RoadMajor — darker gray
            0x4208,  -- 7: Highway — dark gray
            0x3186,  -- 8: Railway — near black
        },
        label_ink   = 0x0000,  -- Black for default place names
        label_halo  = 0xFFFF,  -- White halo
        label_water = 0x18C3,  -- Dark navy on light water
        label_park  = 0x1A40,  -- Dark green on light park
        -- City names use a font with 1 px strokes; thin dark ink inside
        -- a white halo looks hollow, so map_view doubles it (issue #520).
        label_bold_cities = true,
    },
    dark = {
        tiles = {
            0x2104,  -- 1: Land    — slate
            0x19CB,  -- 2: Water   — deep blue
            0x19C3,  -- 3: Park    — deep green
            0x4A49,  -- 4: Building— mid gray
            0x738E,  -- 5: RoadMinor — light-mid gray
            0x9492,  -- 6: RoadMajor — lighter gray
            0xB596,  -- 7: Highway — pale gray
            0xD69A,  -- 8: Railway — near white
        },
        label_ink   = 0xFFFF,  -- White on dark land
        label_halo  = 0x0000,  -- Black halo
        label_water = 0xA65F,  -- Light blue on dark water
        label_park  = 0xA6F4,  -- Light green on dark park
    },
}

--- Returns the map palette/ink struct for the active theme. Falls back to dark
--- when a custom theme has been registered without a matching map palette.
--- @function map_palette()
function theme.map_palette()
    return MAP_PALETTES[theme.name] or MAP_PALETTES.dark
end

-- Accent presets (Display > Accent): accent, deep shade and the ink drawn
-- on top of the accent, 24-bit as on the Accents board. All are >= 8.9:1
-- on INK and their ink >= 8.4:1 on the accent. `light` is the accent used
-- by the light theme: the deep shade darkened until it reaches 4.5:1 on
-- the light S2 surface, so white text on it passes too. `color` is the
-- RGB565 value stored in the accent_color pref (0 = Mint, the default).
theme.ACCENT_PRESETS = {
    { name = "Mint",   hex = 0x7FE3C4, deep = 0x1F8A7A, ink = 0x05231D, light = 0x1A7366 },
    { name = "Sky",    hex = 0x82C8FF, deep = 0x1F6FA8, ink = 0x04182A, light = 0x1D6AA1 },
    { name = "Iris",   hex = 0xABA6FF, deep = 0x5148C2, ink = 0x120F33, light = 0x5148C2 },
    { name = "Orchid", hex = 0xE7A3F7, deep = 0x8A3FA3, ink = 0x2A0B33, light = 0x8A3FA3 },
    { name = "Lime",   hex = 0xC2E870, deep = 0x5E8A1F, ink = 0x1A2605, light = 0x4B6E18 },
    { name = "Frost",  hex = 0xD3E1E8, deep = 0x5F7480, ink = 0x111A1F, light = 0x536670 },
}
for _, p in ipairs(theme.ACCENT_PRESETS) do p.color = c565(p.hex) end

--- Darken an RGB565 color by a factor (0-1)
--- @function darken_rgb565(color, factor)
function theme.darken_rgb565(color, factor)
    factor = factor or 0.5
    local r = math.floor(math.floor(color / 2048) % 32 * factor)
    local g = math.floor(math.floor(color / 32) % 64 * factor)
    local b = math.floor(color % 32 * factor)
    return r * 2048 + g * 32 + b
end

--- Brighten an RGB565 color by a factor (>1). Channels clamp at their max
--- (31 for R/B, 63 for G) so strong factors won't wrap around into dim
--- colours.
--- @function brighten_rgb565(color, factor)
function theme.brighten_rgb565(color, factor)
    factor = factor or 1.2
    local r = math.floor(math.floor(color / 2048) % 32 * factor)
    local g = math.floor(math.floor(color / 32) % 64 * factor)
    local b = math.floor(color % 32 * factor)
    if r > 31 then r = 31 end
    if g > 63 then g = 63 end
    if b > 31 then b = 31 end
    return r * 2048 + g * 32 + b
end

--- Resolve an RGB565 accent to { accent, deep, ink } in RGB565. Presets
--- use their exact board values; a custom colour gets a deep shade (55 %
--- of the way from INK) and an ink (accent hue at ~12 % brightness), then
--- the accent is lightened until it reaches 7:1 on INK and the ink is
--- darkened until it reaches 7:1 on the accent.
--- @function accent_triple(color)
function theme.accent_triple(color)
    color = tonumber(color) or 0
    if color == 0 then color = theme.ACCENT_PRESETS[1].color end
    for _, p in ipairs(theme.ACCENT_PRESETS) do
        if p.color == color then
            return p.color, c565(p.deep), c565(p.ink), p
        end
    end
    local ink_bg = c565(0x0A0E10)
    local acc = theme.ensure_contrast(color, ink_bg, 7)
    local r = (acc >> 11) & 31
    local g = (acc >> 5) & 63
    local b = acc & 31
    local deep = (((1 + (r - 1) * 55 // 100)) << 11)
               | (((3 + (g - 3) * 55 // 100)) << 5)
               | (2 + (b - 2) * 55 // 100)
    local ink = ((r * 12 // 100) << 11) | ((g * 12 // 100) << 5) | (b * 12 // 100)
    ink = theme.ensure_contrast(ink, acc, 7)
    return acc, deep, ink, nil
end

--- Write the accent triple into the active palette, including every
--- legacy token that used to be blue/mint.
--- @function apply_accent(color)
function theme.apply_accent(color)
    local acc, deep, ink, preset = theme.accent_triple(color)
    if theme.name == "light" then
        -- Light surfaces need a dark shade as the visible accent: the
        -- preset's `light` value, or for a custom colour its deep shade
        -- darkened to 4.5:1 on S2 (the darkest light surface). White
        -- text on it then clears 4.5:1 as well.
        if preset then
            acc = c565(preset.light)
        else
            acc = theme.ensure_contrast(deep, palette.S2, 4.5)
        end
        deep, ink = acc, 0xFFFF
    end
    palette.ACCENT      = acc
    palette.ACCENT_DEEP = deep
    palette.ACCENT_INK  = ink
    palette.ACCENT_DIM  = deep
    palette.MINT        = acc
    palette.MINT_INK    = ink
    palette.SUCCESS     = acc
    palette.INFO        = acc
    palette.SELECTION   = palette.S2
    -- The keys written above are ones the high-contrast pass corrects.
    -- Redo those corrections here so a live accent change (the Accent
    -- screen's preview and restore) keeps high contrast intact. Only
    -- these idempotent steps run; the full pass also shifts the text
    -- tiers and must run once per theme.init.
    if theme.hi_contrast then
        local bg = palette.BG
        palette.ACCENT     = theme.ensure_contrast(palette.ACCENT, bg, 4.5)
        palette.ACCENT_DIM = palette.ACCENT
        palette.SELECTION  = theme.ensure_contrast(palette.SELECTION, palette.TEXT, 4.5)
        palette.SUCCESS    = theme.ensure_contrast(palette.SUCCESS, bg, 4.5)
        palette.INFO       = theme.ensure_contrast(palette.INFO, bg, 4.5)
    end
end

--- Compatibility entry point: apply an RGB565 accent without saving it.
--- @function set_accent(color)
function theme.set_accent(color)
    theme.apply_accent(color)
end

--- Save accent color preference and apply it everywhere: palette,
--- high-contrast pass and the contour wallpaper / boot splash colours.
--- @function save_accent(color)
function theme.save_accent(color)
    ez.storage.set_pref("accent_color", color)
    theme.init(theme.name)
    if ez.display.contour_accent then ez.display.contour_accent() end
    local ok, screen = pcall(require, "ezui.screen")
    if ok and screen.rebuild_all then screen.rebuild_all() end
end

--- Pick an accent from a 24-bit hex value (e.g. 0x82C8FF) and persist it.
--- @function set_accent_hex(hex)
function theme.set_accent_hex(hex)
    theme.save_accent(c565(hex))
end

-- ---------------------------------------------------------------------------
-- Accessibility: high contrast and strong focus
-- ---------------------------------------------------------------------------

-- Relative luminance (WCAG 2.x) of an RGB565 colour.
local function luminance(c)
    local function lin(v)
        v = v / 255
        if v <= 0.03928 then return v / 12.92 end
        return ((v + 0.055) / 1.055) ^ 2.4
    end
    local r = math.floor(c / 2048) % 32 * 255 / 31
    local g = math.floor(c / 32) % 64 * 255 / 63
    local b = c % 32 * 255 / 31
    return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
end

--- WCAG contrast ratio between two RGB565 colours (1..21).
--- @function contrast(a, b)
function theme.contrast(a, b)
    local la, lb = luminance(a), luminance(b)
    if la < lb then la, lb = lb, la end
    return (la + 0.05) / (lb + 0.05)
end

-- Blend an RGB565 colour toward white (toward_white = true) or black by
-- `t` (0..1).
local function blend(c, toward_white, t)
    local r = math.floor(c / 2048) % 32
    local g = math.floor(c / 32) % 64
    local b = c % 32
    local tr, tg, tb = 0, 0, 0
    if toward_white then tr, tg, tb = 31, 63, 31 end
    r = math.floor(r + (tr - r) * t + 0.5)
    g = math.floor(g + (tg - g) * t + 0.5)
    b = math.floor(b + (tb - b) * t + 0.5)
    return r * 2048 + g * 32 + b
end

--- Move `fg` away from `bg` in small steps until the pair reaches
--- `ratio`. Keeps the hue recognisable where possible: a dark-theme
--- purple is lightened, a light-theme yellow is darkened.
--- @function ensure_contrast(fg, bg, ratio)
function theme.ensure_contrast(fg, bg, ratio)
    if theme.contrast(fg, bg) >= ratio then return fg end
    -- Head for whichever extreme contrasts more with bg. A plain
    -- luminance < 0.5 cut sends mid tones (e.g. a grey accent behind its
    -- ink) toward white, where 7:1 is out of reach.
    local toward_white = theme.contrast(0xFFFF, bg) > theme.contrast(0x0000, bg)
    for i = 1, 10 do
        local c = blend(fg, toward_white, i / 10)
        if theme.contrast(c, bg) >= ratio then return c end
    end
    return toward_white and 0xFFFF or 0x0000
end

-- Set by theme.init from the `hi_contrast` and `focus_strong` prefs.
-- focus_strong is read by ezui.node to outline the focused widget with
-- the TEXT colour, so focus doesn't depend on the accent colour alone.
theme.hi_contrast  = false
theme.focus_strong = false

local function pref_on(key)
    local v = ez.storage.get_pref(key, 0)
    return v == true or tonumber(v) == 1
end

-- Raise secondary text, borders and accent-derived colours to at least
-- 4.5:1 against the background (3:1 for borders). Applied after the
-- accent so it also corrects user-picked accents such as yellow on the
-- light theme.
local function apply_high_contrast()
    local bg = palette.BG
    palette.TEXT_MUTED = palette.TEXT_SEC
    palette.TEXT_SEC   = palette.TEXT
    palette.TEXT_MUTED = theme.ensure_contrast(palette.TEXT_MUTED, bg, 4.5)
    palette.BORDER     = theme.ensure_contrast(palette.BORDER, bg, 3)
    palette.CONTROL    = theme.ensure_contrast(palette.CONTROL, bg, 4.5)
    palette.ACCENT     = theme.ensure_contrast(palette.ACCENT, bg, 4.5)
    -- Focused buttons draw BG-coloured text on ACCENT, so the same
    -- ratio covers that pairing. Text-input focus borders use ACCENT_DIM.
    palette.ACCENT_DIM = palette.ACCENT
    -- Selected rows draw TEXT on SELECTION.
    palette.SELECTION  = theme.ensure_contrast(palette.SELECTION, palette.TEXT, 4.5)
    for _, k in ipairs({ "SUCCESS", "WARNING", "ERROR", "INFO" }) do
        palette[k] = theme.ensure_contrast(palette[k], bg, 4.5)
    end
end

-- Palettes resolved by theme.with_palette, keyed by name. Cleared on
-- every theme.init because they depend on the accent and accessibility
-- prefs.
local resolved_cache = {}

--- Initialize with a palette name
--- @function init(name)
function theme.init(name)
    resolved_cache = {}
    name = name or "dark"
    local p = palettes[name]
    if not p then p = palettes.dark end
    -- Clear first: tokens only one palette defines (EDGE) must not leak
    -- into the next.
    for k in pairs(palette) do palette[k] = nil end
    for k, v in pairs(p) do palette[k] = v end
    theme.name = name
    -- Apply saved accent color. Coerce via tonumber so a garbage
    -- string pref (e.g. left over from the dev prefs editor) can't
    -- crash boot in darken_rgb565's bit math.
    theme.apply_accent(tonumber(ez.storage.get_pref("accent_color", 0)) or 0)
    theme.hi_contrast  = pref_on("hi_contrast")
    theme.focus_strong = pref_on("focus_strong")
    if theme.hi_contrast then apply_high_contrast() end
end

--- Run fn(...) with another built-in palette active, then restore the
--- current one. The Desktop uses this to draw in the dark palette under
--- the light theme, because its wallpapers (contour field, photos) are
--- dark and light-theme text would not read on them. The palette is
--- resolved once (accent and high contrast included) and cached until
--- the next theme.init. Errors from fn are re-raised after restoring.
--- @function with_palette(name, fn, ...)
function theme.with_palette(name, fn, ...)
    if name == theme.name or not palettes[name] then return fn(...) end
    local saved = {}
    for k, v in pairs(palette) do saved[k] = v end
    local saved_name = theme.name
    local alt = resolved_cache[name]
    if not alt then
        local cache = resolved_cache
        theme.init(name)
        alt = {}
        for k, v in pairs(palette) do alt[k] = v end
        resolved_cache = cache
        resolved_cache[name] = alt
    end
    for k in pairs(palette) do palette[k] = nil end
    for k, v in pairs(alt) do palette[k] = v end
    theme.name = name
    local res = table.pack(pcall(fn, ...))
    for k in pairs(palette) do palette[k] = nil end
    for k, v in pairs(saved) do palette[k] = v end
    theme.name = saved_name
    if not res[1] then error(res[2], 0) end
    return table.unpack(res, 2, res.n)
end

--- Get a color by semantic name
--- @function color(name)
function theme.color(name)
    return palette[name] or 0xF81F -- Magenta = missing color
end

--- Get the full palette table (for direct access)
--- @function colors()
function theme.colors()
    return palette
end

--- Register a custom palette
--- @function register(name, colors)
function theme.register(name, colors)
    palettes[name] = colors
end

--- Switch to a different palette at runtime
--- @function set(name)
function theme.set(name)
    theme.init(name)
end

-- Font helpers
theme.FONT = FONTS

--- Measure text width in current font
--- @function text_width(text)
function theme.text_width(text)
    return ez.display.text_width(text)
end

--- Get current font metrics
--- @function font_height()
function theme.font_height()
    return ez.display.get_font_height()
end

--- Font width.
--- @function font_width()
function theme.font_width()
    return ez.display.get_font_width()
end

--- Set the active font size, resetting the style axis to regular unless
--- a specific style is requested.
--- @function set_font(size, style)
function theme.set_font(size, style)
    ez.display.set_font_size(size or "medium")
    ez.display.set_font_style(style or "regular")
end

--- Set the style axis without touching size. Useful for rich-text runs that
--- share a size but flip between regular/bold/italic.
--- @function set_font_style(style)
function theme.set_font_style(style)
    ez.display.set_font_style(style or "regular")
end

--- Create an RGB565 color from 0-255 components
--- @function rgb(r, g, b)
function theme.rgb(r, g, b)
    return ez.display.rgb(r, g, b)
end

-- ---------------------------------------------------------------------------
-- Text size. Picks the C++ font step (ez.display.set_text_step) and a metrics
-- table; layout code reads theme.M and theme.SP instead of constants, so rows,
-- bars and buttons follow the font height. Sizes: "normal" (step 0), "large"
-- (step 1) and "xlarge" (step 2).
-- ---------------------------------------------------------------------------

theme.METRICS = {
    normal = {
        TOP_H = 20, HINT_H = 16, ROW_H = 28, ROW2_H = 34,
        BTN_H = 28, FIELD_H = 26, COUNTER_H = 13, TILE = 20, KEYCAP_H = 12,
    },
    large = {
        TOP_H = 26, HINT_H = 20, ROW_H = 34, ROW2_H = 46,
        BTN_H = 34, FIELD_H = 32, COUNTER_H = 20, TILE = 28, KEYCAP_H = 16,
    },
    xlarge = {
        TOP_H = 32, HINT_H = 26, ROW_H = 42, ROW2_H = 62,
        BTN_H = 42, FIELD_H = 38, COUNTER_H = 26, TILE = 36, KEYCAP_H = 22,
    },
}

--- Spacing tokens (pixels) per size: s = tight gaps between related items,
--- m = default padding, l = section gaps and outer margins.
theme.SPACING = {
    normal = { s = 4, m = 8,  l = 12 },
    large  = { s = 5, m = 10, l = 14 },
    xlarge = { s = 6, m = 12, l = 16 },
}

theme.TEXT_STEPS = { normal = 0, large = 1, xlarge = 2 }
theme.M = theme.METRICS.normal
theme.SP = theme.SPACING.normal
theme.text_size = "normal"       -- size in effect right now
theme.user_text_size = "normal"  -- size the user chose (differs while a fixed-layout screen is on top)

--- Apply "normal", "large" or "xlarge" without persisting. Unknown values
--- fall back to "normal". Unless `transient` is true the size is also
--- remembered as the user's choice.
--- @function apply_text_size(size, transient)
function theme.apply_text_size(size, transient)
    if not theme.TEXT_STEPS[size] then size = "normal" end
    if not transient then theme.user_text_size = size end
    theme.text_size = size
    -- theme.M = text-size metrics + size-class metrics + the class itself,
    -- so one table answers both "how tall is a row" and "how much room is
    -- there". Rebuilt here because text size changes at runtime.
    local m = {}
    for k, v in pairs(theme.METRICS[size]) do m[k] = v end
    local cls = theme.size_class()
    for k, v in pairs(theme.SIZE_METRICS[cls]) do m[k] = v end
    m.CLASS = cls
    m.COMPACT = cls == "compact"
    m.WIDE = cls == "wide"
    theme.M = m
    theme.SP = theme.SPACING[size]
    theme.STATUS_H = theme.M.TOP_H
    if ez.display.set_text_step then
        ez.display.set_text_step(theme.TEXT_STEPS[size])
    end
end

--- Switch to Normal while a screen with a fixed layout (games,
--- terminal; `fixed_text = true` in the screen def) is on top, and back to
--- the user's size otherwise. Called by the screen stack.
--- @function sync_text_size(fixed)
function theme.sync_text_size(fixed)
    local want = fixed and "normal" or theme.user_text_size
    if want ~= theme.text_size then theme.apply_text_size(want, true) end
end

--- Draw with the Normal font table regardless of Large text. Used for
--- content that must keep a fixed pixel size while the surrounding chrome
--- scales, e.g. map place names and peer names, whose layout depends on
--- label widths and would collide far more at the larger sizes.
--- Calls fn(...) and restores the active text step afterwards, also when
--- fn raises.
--- @function with_fixed_text(fn, ...)
function theme.with_fixed_text(fn, ...)
    local step = theme.TEXT_STEPS[theme.text_size] or 0
    if step == 0 or not ez.display.set_text_step then return fn(...) end
    ez.display.set_text_step(0)
    local res = table.pack(pcall(fn, ...))
    ez.display.set_text_step(step)
    if not res[1] then error(res[2], 0) end
    return table.unpack(res, 2, res.n)
end

--- Persist the text size (pref text_size) and apply it.
--- @function set_text_size(size)
function theme.set_text_size(size)
    if not theme.TEXT_STEPS[size] then size = "normal" end
    ez.storage.set_pref("text_size", size)
    theme.apply_text_size(size)
    local ok, screen = pcall(require, "ezui.screen")
    if ok and screen.rebuild_all then screen.rebuild_all() end
end

--- Test hook: apply a text size for this session only (the saved pref is
--- untouched, so a reboot restores it) and repaint. Lets every screen be
--- checked at each size through tools/remote without changing settings.
--- @function force_text_size(size)
function theme.force_text_size(size)
    theme.apply_text_size(size)
    local ok, screen = pcall(require, "ezui.screen")
    if ok and screen.rebuild_all then screen.rebuild_all() end
end

theme.init("dark")
theme.apply_text_size(ez.storage.get_pref("text_size", "normal"))

return theme
