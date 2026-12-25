-- WCAG contrast thresholds for both built-in palettes and every accent
-- preset (issues #517-#520). Text pairs must reach 4.5:1, UI edges
-- (focus rings, light-theme surface outlines, control edges) 3:1.
-- Run: tools/bin/lua32 tools/tests/theme_contrast.lua
package.path = 'lua/?.lua;' .. package.path
local prefs = {}
ez = {
    storage = {
        get_pref = function(k, d) if prefs[k] == nil then return d end return prefs[k] end,
        set_pref = function(k, v) prefs[k] = v; return true end,
    },
    display = {},
}
local theme = require('ezui.theme')

local TEXT_TOKENS = { 'TEXT', 'TEXT_SEC', 'MUTED', 'TEXT_MUTED', 'AMBER', 'RED',
    'ACCENT', 'SUCCESS', 'WARNING', 'ERROR', 'INFO' }
local SURFACES = { 'INK', 'S1', 'S2' }
local failures = 0

local function check(label, a, b, min)
    local r = theme.contrast(a, b)
    if r < min then
        failures = failures + 1
        print(string.format('FAIL %-40s %.2f < %.1f', label, r, min))
    end
end

local function check_palette(tag)
    local c = theme.colors()
    for _, fg in ipairs(TEXT_TOKENS) do
        for _, bg in ipairs(SURFACES) do
            check(tag .. ' ' .. fg .. '/' .. bg, c[fg], c[bg], 4.5)
        end
    end
    check(tag .. ' ACCENT_INK/ACCENT', c.ACCENT_INK, c.ACCENT, 4.5)
    for _, bg in ipairs(SURFACES) do
        check(tag .. ' focus ring ACCENT/' .. bg, c.ACCENT, c[bg], 3)
    end
    -- Unfocused buttons, fields and dropdowns (dl.control) sit on the
    -- page (INK) or inside a card (S1/S2); their edge must reach 3:1 on
    -- each (issue #511).
    assert(c.CONTROL, tag .. ' lacks CONTROL')
    for _, bg in ipairs(SURFACES) do
        check(tag .. ' control edge CONTROL/' .. bg, c.CONTROL, c[bg], 3)
    end
    if c.EDGE then
        check(tag .. ' EDGE/INK', c.EDGE, c.INK, 3)
        check(tag .. ' EDGE/S1', c.EDGE, c.S1, 3)
    end
end

local customs = { 0xFFE000, 0x00FF00, 0xFF0000, 0x808080 }

for _, name in ipairs({ 'dark', 'light' }) do
    for _, p in ipairs(theme.ACCENT_PRESETS) do
        prefs.accent_color = p.color
        theme.init(name)
        check_palette(name .. '/' .. p.name)
    end
    for _, hex in ipairs(customs) do
        prefs.accent_color = theme.hex565(hex)
        theme.init(name)
        check_palette(string.format('%s/custom %06X', name, hex))
    end
    -- High contrast must keep (or raise) the control edge.
    prefs.hi_contrast = 1
    for _, p in ipairs(theme.ACCENT_PRESETS) do
        prefs.accent_color = p.color
        theme.init(name)
        check_palette(name .. '/hc/' .. p.name)
        check(name .. '/hc/' .. p.name .. ' CONTROL/BG 4.5', theme.colors().CONTROL,
            theme.colors().BG, 4.5)
    end
    prefs.hi_contrast = nil
    prefs.accent_color = nil

    theme.init(name)
    local m = theme.map_palette()
    check(name .. ' map label_ink/halo', m.label_ink, m.label_halo, 4.5)
    check(name .. ' map label_ink/land', m.label_ink, m.tiles[1], 4.5)
    check(name .. ' map label_water/water', m.label_water, m.tiles[2], 4.5)
end

-- The light theme must define the surface outline, the dark one must not
-- (the dark design is borderless).
theme.init('light'); assert(theme.colors().EDGE, 'light theme lacks EDGE')
theme.init('dark'); assert(theme.colors().EDGE == nil, 'dark theme gained EDGE')

-- Desktop draws through with_palette('dark') under light: inside it the
-- dark values and name apply, and the light palette comes back afterwards,
-- also when the callback raises.
theme.init('dark')
local dark_text, dark_accent = theme.color('TEXT'), theme.color('ACCENT')
theme.init('light')
local light_text = theme.color('TEXT')
local seen = theme.with_palette('dark', function(a)
    assert(theme.name == 'dark' and a == 7)
    return { theme.color('TEXT'), theme.color('ACCENT'), theme.map_palette().tiles[1] }
end, 7)
assert(seen[1] == dark_text and seen[2] == dark_accent, 'with_palette did not apply dark')
assert(theme.name == 'light' and theme.color('TEXT') == light_text, 'with_palette did not restore')
assert(not pcall(theme.with_palette, 'dark', function() error('boom') end))
assert(theme.name == 'light' and theme.color('TEXT') == light_text, 'restore after error')
-- Same palette: plain call.
assert(theme.with_palette('light', function() return 5 end) == 5)

if failures > 0 then
    print(failures .. ' contrast failure(s)')
    os.exit(1)
end
print('theme_contrast: ok')
