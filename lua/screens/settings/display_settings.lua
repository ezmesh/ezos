-- Display settings: accent, text size, wallpaper, backlights (as percent),
-- screensaver and touch. Layout follows the Display design board.

-- Animated wallpaper styles, cycled by Enter in the order below.
local WALL_STYLE_LABEL = {
    lines = "Lines", terraces = "Terraces", ripple = "Ripple", dither = "Dither",
}
local WALL_STYLE_NEXT = {
    lines = "terraces", terraces = "ripple", ripple = "dither", dither = "lines",
}

local ui        = require("ezui")
local theme     = require("ezui.theme")
local node_mod  = require("ezui.node")
local focus_mod = require("ezui.focus")

-- Accent row: label, a 10 px dot in the current accent, the accent's
-- name (or custom hex) in muted text and a chevron. Opens Display > Accent.
if not node_mod.handler("accent_row") then
    node_mod.register("accent_row", {
        focusable = true,
        measure = function(n, max_w, max_h)
            return max_w, theme.M.ROW_H
        end,
        draw = function(n, d, x, y, w, h)
            local dl = require("ezui.dl")
            if n._focused then dl.focus_box(d, x, y, w, h, 2) end
            dl.font("body")
            local fh = theme.font_height()
            d.draw_text(x + 8, y + (h - fh) // 2, "Accent", dl.c("TEXT"))
            local rx = x + w - 8
            dl.chevron(d, rx - 4, y + h // 2 - 2,
                n._focused and dl.c("ACCENT") or dl.c("MUTED"))
            rx = rx - 12
            local v = n.value or ""
            local vw = theme.text_width(v)
            d.draw_text(rx - vw, y + (h - fh) // 2, v, dl.c("MUTED"))
            rx = rx - vw - 6
            dl.box(d, rx - 10, y + (h - 10) // 2, 10, 10, 1, dl.c("ACCENT"))
        end,
        on_activate = function(n)
            if n.on_press then n.on_press() end
            return "handled"
        end,
    })
end

-- Name of the saved accent: preset name, or "#RRGGBB" for a custom one.
local function accent_name()
    local c = tonumber(ez.storage.get_pref("accent_color", 0)) or 0
    if c == 0 then return theme.ACCENT_PRESETS[1].name end
    for _, p in ipairs(theme.ACCENT_PRESETS) do
        if p.color == c then return p.name end
    end
    local r5, g6, b5 = (c >> 11) & 0x1F, (c >> 5) & 0x3F, c & 0x1F
    return string.format("#%02X%02X%02X",
        (r5 << 3) | (r5 >> 2), (g6 << 2) | (g6 >> 4), (b5 << 3) | (b5 >> 2))
end

-- Backlight values are stored 0..255 (screen_bright, kb_backlight) and
-- shown as percent like the board's Screen / Keyboard sliders.
local function to_pct(v) return math.floor(v * 100 / 255 + 0.5) end
local function from_pct(p) return math.floor(p * 255 / 100 + 0.5) end

-- Screen-wide hints only: the focused row adds its own ("toggle",
-- "adjust", "choose", "open") in front of these (ezui.hints).
local HINTS = { { "ud", "move" }, { "back", "back" } }

local Display = { title = "Display" }

local ROTATE_LABELS = { "Off", "On boot", "Every time shown" }
local ROTATE_VALUES = { "off", "boot", "shown" }

-- Keyboard light auto-off after the last key (pref kb_bl_secs, seconds).
local KB_OFF_OPTIONS = {
    { label = "Keys: off after 5 s",  value = 5 },
    { label = "Keys: off after 10 s", value = 10 },
    { label = "Keys: off after 30 s", value = 30 },
    { label = "Keys: off after 60 s", value = 60 },
    { label = "Keys: stay lit",       value = 0 },
}

local SCREENSAVER_OPTIONS = {
    { label = "Off",     value = 0 },
    { label = "1 min",   value = 60 },
    { label = "2 min",   value = 120 },
    { label = "5 min",   value = 300 },
    { label = "10 min",  value = 600 },
    { label = "30 min",  value = 1800 },
}

-- Panel-off delay is added AFTER the screensaver fires, so the user-
-- visible "turn off screen after" is ss_timeout + this. 0 disables.
local DISPLAY_OFF_OPTIONS = {
    { label = "Never",   value = 0 },
    { label = "1 min",   value = 1 },
    { label = "2 min",   value = 2 },
    { label = "5 min",   value = 5 },
    { label = "15 min",  value = 15 },
    { label = "30 min",  value = 30 },
}

function Display.initial_state()
    local ss_val = tonumber(ez.storage.get_pref("ss_timeout", 0)) or 0
    local ss_idx = 1
    for i, opt in ipairs(SCREENSAVER_OPTIONS) do
        if opt.value == ss_val then ss_idx = i break end
    end
    local off_val = tonumber(ez.storage.get_pref("disp_off_delay", 5)) or 5
    local off_idx = 4  -- default to "5 min"
    for i, opt in ipairs(DISPLAY_OFF_OPTIONS) do
        if opt.value == off_val then off_idx = i break end
    end
    local wp_val = ez.storage.get_pref("wp_rotate", "boot")
    local wp_idx = 1
    for i, v in ipairs(ROTATE_VALUES) do
        if v == wp_val then wp_idx = i break end
    end
    return {
        brightness   = tonumber(ez.storage.get_pref("screen_bright", 200)) or 200,
        kb_backlight = tonumber(ez.storage.get_pref("kb_backlight", 0)) or 0,
        kb_off = (function()
            local v = tonumber(ez.storage.get_pref("kb_bl_secs", 10)) or 10
            for i, o in ipairs(KB_OFF_OPTIONS) do
                if o.value == v then return i end
            end
            return 2
        end)(),
        screensaver  = ss_idx,
        autodim      = (ez.storage.get_pref("ss_autodim", "1") == "1"),
        ss_bright    = tonumber(ez.storage.get_pref("ss_bright", 30)) or 30,
        disp_off     = off_idx,
        wp_rotate    = wp_idx,
    }
end

function Display:build(state)
    local content = {}
    local function add(n) content[#content + 1] = n end

    add(ui.section_label("Theme"))
    add({
        type = "accent_row",
        value = accent_name(),
        hints = { { "enter", "open" } },
        on_press = function()
            local s = require("ezui.screen")
            local def = require("screens.settings.accent")
            s.push(s.create(def, def.initial_state()))
        end,
    })
    add(ui.list_item({
        title = "Text size",
        hints = { { "enter", "change" } },
        trailing = ({ normal = "Normal", large = "Large", xlarge = "Extra large" })[theme.user_text_size],
        on_press = function()
            local nxt = { normal = "large", large = "xlarge", xlarge = "normal" }
            theme.set_text_size(nxt[theme.user_text_size] or "normal")
            self:set_state({})
        end,
    }))
    add(ui.toggle("Animated wallpaper",
        ez.storage.get_pref("wall_anim", "1") ~= "0", {
        on_change = function(on)
            ez.storage.set_pref("wall_anim", on and "1" or "0")
        end,
    }))
    add(ui.list_item({
        title = "Wallpaper style",
        hints = { { "enter", "change" } },
        trailing = WALL_STYLE_LABEL[ez.storage.get_pref("wall_style", "lines")] or "Lines",
        on_press = function()
            local cur = ez.storage.get_pref("wall_style", "lines")
            local nxt = WALL_STYLE_NEXT[cur] or "terraces"
            ez.storage.set_pref("wall_style", nxt)
            if ez.display.contour_style then ez.display.contour_style(nxt) end
            self:set_state({})
        end,
    }))
    add(ui.toggle("Dark mode", theme.name == "dark", {
        on_change = function(on)
            local name = on and "dark" or "light"
            theme.set(name)
            ez.storage.set_pref("theme", name)
            self:set_state({})
        end,
    }))

    add(ui.section_label("Backlight"))
    add(ui.slider({
        label = "Screen",
        value = to_pct(state.brightness),
        min = 5, max = 100, step = 5,
        on_change = function(pct)
            local val = math.max(10, from_pct(pct))
            ez.display.set_brightness(val)
            ez.storage.set_pref("screen_bright", val)
            state.brightness = val
        end,
    }))
    add(ui.slider({
        label = "Keyboard",
        value = to_pct(state.kb_backlight),
        min = 0, max = 100, step = 5,
        on_change = function(pct)
            local val = from_pct(pct)
            ez.keyboard.set_backlight(val)
            ez.storage.set_pref("kb_backlight", val)
            state.kb_backlight = val
            local scr = require("ezui.screen")
            scr._kb_lit = val > 0
            scr._kb_lit_at = ez.system.millis()
        end,
    }))
    content[#content + 1] = ui.padding({ 2, 6, 2, 6 },
        ui.dropdown(KB_OFF_OPTIONS, {
            value = state.kb_off,
            on_change = function(idx)
                local val = KB_OFF_OPTIONS[idx].value
                ez.storage.set_pref("kb_bl_secs", val)
                require("ezui.screen")._kb_off_ms = val * 1000
                state.kb_off = idx
            end,
        })
    )

    add(ui.section_label("Screensaver"))
    content[#content + 1] = ui.padding({ 2, 6, 2, 6 },
        ui.dropdown(SCREENSAVER_OPTIONS, {
            value = state.screensaver,
            on_change = function(idx)
                local val = SCREENSAVER_OPTIONS[idx].value
                ez.storage.set_pref("ss_timeout", val)
                state.screensaver = idx
            end,
        })
    )
    content[#content + 1] = ui.padding({ 2, 8, 4, 8 },
        ui.text_widget(
            "Cycles animated patterns to exercise all subpixels and "
            .. "prevent LCD image persistence.",
            { wrap = true, color = "TEXT_MUTED", font = "ark10" })
    )

    content[#content + 1] = ui.padding({ 8, 6, 2, 6 },
        ui.toggle("Auto-dim before screensaver", state.autodim, {
            on_change = function(on)
                state.autodim = on
                ez.storage.set_pref("ss_autodim", on and "1" or "0")
            end,
        })
    )

    content[#content + 1] = ui.padding({ 2, 6, 2, 6 },
        ui.slider({
            label = "Screensaver brightness %",
            value = state.ss_bright,
            min = 10, max = 100, step = 5,
            on_change = function(val)
                ez.storage.set_pref("ss_bright", val)
                state.ss_bright = val
            end,
        })
    )

    content[#content + 1] = ui.padding({ 8, 8, 2, 8 },
        ui.text_widget("Turn off screen after",
            { color = "TEXT", font = "ark10" })
    )
    content[#content + 1] = ui.padding({ 2, 6, 2, 6 },
        ui.dropdown(DISPLAY_OFF_OPTIONS, {
            value = state.disp_off,
            on_change = function(idx)
                local val = DISPLAY_OFF_OPTIONS[idx].value
                ez.storage.set_pref("disp_off_delay", val)
                state.disp_off = idx
            end,
        })
    )
    content[#content + 1] = ui.padding({ 2, 8, 4, 8 },
        ui.text_widget(
            "Added on top of the screensaver timeout. The backlight "
            .. "turns fully off and the display stops rendering until "
            .. "input or a notification wakes it.",
            { wrap = true, color = "TEXT_MUTED", font = "ark10" })
    )

    add(ui.section_label("Wallpaper"))
    content[#content + 1] = ui.padding({ 2, 6, 2, 6 },
        ui.dropdown(ROTATE_LABELS, {
            value = state.wp_rotate,
            on_change = function(idx)
                local v = ROTATE_VALUES[idx] or "off"
                state.wp_rotate = idx
                ez.storage.set_pref("wp_rotate", v)
            end,
        })
    )

    content[#content + 1] = ui.padding({ 2, 6, 2, 6 },
        ui.toggle("Animated boot splash",
            ez.storage.get_pref("boot_anim", "1") ~= "0", {
            on_change = function(on)
                ez.storage.set_pref("boot_anim", on and "1" or "0")
            end,
        })
    )
    content[#content + 1] = ui.padding({ 2, 8, 4, 8 },
        ui.text_widget(
            "Moving contour lines behind the Desktop and the "
            .. "boot logo. Off draws the wallpaper image instead.",
            { wrap = true, color = "TEXT_MUTED", font = "ark10" })
    )

    -- Mouse-mode toggle. Lives here rather than in its own Touch
    -- screen because the only interactive setting is the on/off
    -- flag; nesting it under Display keeps the settings tree shallow.
    -- The toggle just delegates to touch_input.set_mouse_mode which
    -- handles persistence, cursor reset, and the screen invalidate.
    local touch_input = require("ezui.touch_input")
    if touch_input.touch_enabled() then
        add(ui.section_label("Touch"))
        content[#content + 1] = ui.padding({ 2, 6, 2, 6 },
            ui.toggle("Mouse cursor mode", touch_input.mouse_mode, {
                on_change = function(on)
                    touch_input.set_mouse_mode(on)
                end,
            })
        )
        content[#content + 1] = ui.padding({ 2, 8, 8, 8 },
            ui.text_widget(
                "Drag to move a crosshair instead of tapping the screen "
                .. "directly; tap to click at the crosshair. Useful for "
                .. "small targets but disables drag gestures (slider "
                .. "scrub, paint freehand, drag-scroll).",
                { wrap = true, color = "TEXT_MUTED", font = "ark10" })
        )
        content[#content + 1] = ui.padding({ 2, 6, 2, 6 },
            ui.toggle("Scroll momentum", touch_input.fling_enabled(), {
                on_change = function(on)
                    touch_input.set_fling_enabled(on)
                end,
            })
        )
        content[#content + 1] = ui.padding({ 2, 8, 8, 8 },
            ui.text_widget(
                "Lists keep gliding after a quick swipe and slow down "
                .. "on their own. Touch the screen or press a key to stop.",
                { wrap = true, color = "TEXT_MUTED", font = "ark10" })
        )
    end

    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("Display", { back = true }),
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, content)),
        { type = "dl_hint_bar", hints = HINTS },
    })
end

function Display:on_enter()
    -- Back from Display > Accent: refresh the accent dot and name.
    self:set_state({})
end

function Display:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then return "pop" end
    return nil
end

return Display
