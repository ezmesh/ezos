-- Display > Accent: six presets plus a custom colour, with a live preview.
--
-- Moving along the preset strip applies the highlighted accent to the
-- running palette without saving it, so the whole screen (focus ring,
-- preview row, toggle, section labels) shows what the choice looks like.
-- Enter saves it (pref accent_color, RGB565); leaving with Back restores
-- the saved accent. "Custom colour" opens the colour picker and saves
-- the picked colour through theme.set_accent_hex, which derives the deep
-- and ink shades.

local ui         = require("ezui")
local node       = require("ezui.node")
local theme      = require("ezui.theme")
local dl         = require("ezui.dl")
local screen_mod = require("ezui.screen")

local Accent = { title = "Accent" }

local SW = 26          -- swatch size in pixels
local HINTS = { { "lr", "choose" }, { "enter", "apply" }, { "back", "back" } }

local function saved_color()
    return tonumber(ez.storage.get_pref("accent_color", 0)) or 0
end

-- Index of the preset matching an RGB565 accent (0 = Mint), or nil.
local function preset_index(color)
    if color == 0 then return 1 end
    for i, p in ipairs(theme.ACCENT_PRESETS) do
        if p.color == color then return i end
    end
    return nil
end

-- RGB565 -> "#RRGGBB" with the low bits replicated.
local function hex_of(c)
    local r5, g6, b5 = (c >> 11) & 0x1F, (c >> 5) & 0x3F, c & 0x1F
    return string.format("#%02X%02X%02X",
        (r5 << 3) | (r5 >> 2), (g6 << 2) | (g6 >> 4), (b5 << 3) | (b5 >> 2))
end

-- Preset strip: six stepped swatches with a name under each. The saved
-- preset carries a check mark in its ink; the highlighted one gets a 2 px
-- TEXT ring (accent ring while the strip has focus).
if not node.handler("accent_swatches") then
    node.register("accent_swatches", {
        focusable = true,
        measure = function(n, max_w, max_h)
            dl.font("sec")
            return max_w, SW + 4 + 3 + theme.font_height() + 2
        end,
        draw = function(n, d, x, y, w, h)
            local presets = theme.ACCENT_PRESETS
            local cnt = #presets
            local pad = 10
            local step = (w - pad * 2 - SW) / (cnt - 1)
            dl.font("sec")
            local fh = theme.font_height()
            for i, p in ipairs(presets) do
                local sx = x + pad + math.floor((i - 1) * step)
                local sy = y + 2
                local hl = (i == n.sel)
                if hl then
                    dl.ring(d, sx - 2, sy - 2, SW + 4, SW + 4, 2,
                        n._focused and dl.c("ACCENT") or dl.c("TEXT"), dl.c("INK"), 2)
                end
                dl.box(d, sx, sy, SW, SW, 2, theme.hex565(p.hex))
                if i == n.saved then
                    dl.icon(d, "check", sx + (SW - 16) // 2, sy + (SW - 16) // 2,
                        theme.hex565(p.ink))
                end
                dl.font("sec")
                local tw = theme.text_width(p.name)
                d.draw_text(sx + (SW - tw) // 2, sy + SW + 5, p.name,
                    hl and dl.c("TEXT") or dl.c("MUTED"))
            end
        end,
        on_key = function(n, key)
            if not n._focused then return nil end
            local cnt = #theme.ACCENT_PRESETS
            if key.special == "LEFT" and n.sel > 1 then
                n.on_move(n.sel - 1); return "handled"
            elseif key.special == "RIGHT" and n.sel < cnt then
                n.on_move(n.sel + 1); return "handled"
            elseif key.special == "LEFT" or key.special == "RIGHT" then
                return "handled"
            end
            return nil
        end,
        on_activate = function(n)
            if n.on_apply then n.on_apply() end
            return "handled"
        end,
        -- A tap picks and applies the swatch under the finger. Each
        -- swatch owns a full-height column (a sixth of the strip, about
        -- 50 x 45 px), well above the 26 px it draws.
        on_touch_down = function(n, x, y) end,
        on_touch_up = function(n, x, y, dx, dy)
            if math.abs(dx or 0) > 12 or math.abs(dy or 0) > 12 then return end
            local cnt = #theme.ACCENT_PRESETS
            local w = n._aw or 320
            local i = math.floor((x - (n._x or 0)) * cnt / w) + 1
            if i < 1 or i > cnt then return end
            if i ~= n.sel then n.on_move(i) end
            if n.on_apply then n.on_apply() end
        end,
    })
end

-- Preview: a focused list row with an icon tile and a counter, then a
-- toggle row, drawn with the live accent. Not focusable.
if not node.handler("accent_preview") then
    node.register("accent_preview", {
        measure = function(n, max_w, max_h)
            return max_w, theme.M.ROW_H * 2 + 2
        end,
        draw = function(n, d, x, y, w, h)
            local rh = theme.M.ROW_H
            dl.focus_box(d, x, y, w, rh, 2)
            local ts = theme.M.TILE
            dl.icon_tile(d, "msg", x + 8, y + (rh - ts) // 2, false, ts)
            dl.font("body")
            local fh = theme.font_height()
            d.draw_text(x + 8 + ts + 8, y + (rh - fh) // 2, "Messages", dl.c("TEXT"))
            local cw = dl.counter_width(2)
            dl.counter(d, x + w - 8 - cw, y + (rh - theme.M.COUNTER_H) // 2, 2)

            local ry = y + rh + 2
            dl.font("body")
            d.draw_text(x + 8, ry + (rh - fh) // 2, "Wallpaper", dl.c("TEXT"))
            local sw, sh = 26, 14
            local sx = x + w - sw - 8
            local sy = ry + (rh - sh) // 2
            dl.box(d, sx, sy, sw, sh, 2, dl.c("ACCENT"))
            dl.box(d, sx + sw - 12, sy + 2, 10, 10, 1, dl.c("ACCENT_INK"))
        end,
    })
end

function Accent.initial_state()
    local c = saved_color()
    local idx = preset_index(c)
    return { saved = idx, sel = idx or 1, custom = (idx == nil) and c or nil }
end

-- Apply the saved accent again (used when leaving without applying).
local function restore()
    theme.apply_accent(saved_color())
end

function Accent:build(state)
    local strip = {
        type = "accent_swatches",
        sel = state.sel, saved = state.saved,
        on_move = function(i)
            state.sel = i
            theme.apply_accent(theme.ACCENT_PRESETS[i].color)
            self:set_state({})
        end,
        on_apply = function()
            local p = theme.ACCENT_PRESETS[state.sel]
            theme.save_accent(state.sel == 1 and 0 or p.color)
            state.saved = state.sel
            state.custom = nil
            self:set_state({})
        end,
    }

    local cur = saved_color()
    local custom_val = state.custom and hex_of(state.custom)
        or hex_of(theme.color("ACCENT"))

    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("Accent", { back = true }),
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, {
            ui.section_label("Presets"),
            strip,
            ui.list_item({
                title = "Custom colour",
                trailing = custom_val,
                on_press = function()
                    local Picker = require("screens.pickers.color")
                    local c = (cur ~= 0) and cur or theme.ACCENT_PRESETS[1].color
                    local r5, g6, b5 = (c >> 11) & 0x1F, (c >> 5) & 0x3F, c & 0x1F
                    screen_mod.push(screen_mod.create(Picker, Picker.initial_state({
                        title = "Custom colour",
                        accent = true,
                        r = (r5 << 3) | (r5 >> 2),
                        g = (g6 << 2) | (g6 >> 4),
                        b = (b5 << 3) | (b5 >> 2),
                        on_pick = function(r, g, b)
                            theme.set_accent_hex((r << 16) | (g << 8) | b)
                            local saved = saved_color()
                            state.saved = preset_index(saved)
                            state.sel = state.saved or state.sel
                            state.custom = (state.saved == nil) and saved or nil
                        end,
                    })))
                end,
            }),
            ui.section_label("Preview"),
            { type = "accent_preview" },
        })),
        { type = "dl_hint_bar", hints = HINTS },
    })
end

function Accent:on_enter()
    -- Back from the picker: the palette may have changed underneath.
    self:set_state({})
end

function Accent:on_exit()
    restore()
end

function Accent:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then
        restore()
        return "pop"
    end
    return nil
end

return Accent
