-- ezui.widgets: All UI widgets
-- Each widget is a node type registered with the node system.

local node = require("ezui.node")
local theme = require("ezui.theme")
local text_util = require("ezui.text")
local charset = require("util.charset")
local focus_mod = require("ezui.focus")
local async = require("ezui.async")
local charset = require("util.charset")

-- A BACKSPACE arriving within this many ms of the previous one on the
-- same text_input is treated as keyboard auto-repeat (see on_key).
local BACK_REPEAT_MS = 600

-- Lazy UI-sound hook. ui_sounds is itself gated on a user preference; it
-- returns nil/no-op if the toggle is off, so widgets can fire events
-- unconditionally.
local _sounds
local function play_sound(event)
    if not _sounds then _sounds = require("services.ui_sounds") end
    _sounds.play(event)
end

-- Lazy screen reference — ezui.screen requires theme/node/focus but not
-- widgets, so a lazy require here avoids a circular load order.
local _screen
local function invalidate()
    if not _screen then _screen = require("ezui.screen") end
    _screen.invalidate()
end

-- Design kit (stepped boxes, focus ring, icons, indicators). Loaded
-- lazily: ezui.dl requires ezui.node and ezui.theme only.
local _dl
local function DL()
    if not _dl then _dl = require("ezui.dl") end
    return _dl
end

-- Row heights and control sizes follow the active text size.
local function M() return theme.M end

local function touch_floor(h)
    local touch_input = require("ezui.touch_input")
    if touch_input.touch_enabled() and h < touch_input.MIN_TARGET_H then
        return touch_input.MIN_TARGET_H
    end
    return h
end

local W = {}

-- ---------------------------------------------------------------------------
-- Text: static text display with optional wrapping
-- ---------------------------------------------------------------------------

-- A single-line text node coloured ACCENT is how screens write section
-- headers ("Theme", "Backlights"); it renders as a design section label:
-- mono capitals in the accent.
local function is_section(n)
    return n.color == "ACCENT" and not n.wrap and not n.plain
end

-- Strings reaching the bitmap fonts must be printable ASCII (see
-- util.charset). Text and list rows often carry peer-supplied names, so
-- the widgets sanitise here instead of trusting every call site. The
-- result is cached on the node and recomputed only when value changes.
local function safe_value(n)
    local v = n.value
    if v ~= n._raw then
        n._raw = v
        if v and n.wrap then
            -- Wrapped text keeps its line breaks: text.wrap() splits on
            -- "\n", so only the pieces between them are sanitised.
            -- Otherwise ascii() would draw each newline as "?".
            n._safe = (tostring(v):gsub("[^\n]+", function(seg)
                return (charset.ascii(seg))
            end))
        else
            n._safe = v and charset.ascii(v) or ""
        end
    end
    return n._safe or ""
end

node.register("text", {
    measure = function(n, max_w, max_h)
        safe_value(n)
        if is_section(n) then
            theme.set_font("mono")
            return math.min(theme.text_width(safe_value(n):upper()), max_w),
                theme.font_height()
        end
        local font = n.font or "ark12"
        theme.set_font(font, n.style or "regular")
        local fh = theme.font_height()
        local str = safe_value(n)

        if n.wrap then
            local lines = text_util.wrap(str, max_w)
            n._lines = lines
            local max_line_w = 0
            for _, line in ipairs(lines) do
                local lw = theme.text_width(line)
                if lw > max_line_w then max_line_w = lw end
            end
            return max_w, #lines * fh
        else
            return theme.text_width(str), fh
        end
    end,

    draw = function(n, d, x, y, w, h)
        if is_section(n) then
            theme.set_font("mono")
            d.draw_text(x, y, safe_value(n):upper(), theme.color("ACCENT"))
            return
        end
        local font = n.font or "ark12"
        theme.set_font(font, n.style or "regular")
        local color = theme.color(n.color or "TEXT")
        local fh = theme.font_height()

        if n._lines then
            for i, line in ipairs(n._lines) do
                local lx = x
                if n.text_align == "center" then
                    lx = x + math.floor((w - theme.text_width(line)) / 2)
                elseif n.text_align == "right" then
                    lx = x + w - theme.text_width(line)
                end
                d.draw_text(lx, y + (i - 1) * fh, line, color)
            end
        else
            local str = safe_value(n)
            if theme.text_width(str) > w then
                str = text_util.truncate(str, w)
            end
            local lx = x
            if n.text_align == "center" then
                lx = x + math.floor((w - theme.text_width(str)) / 2)
            elseif n.text_align == "right" then
                lx = x + w - theme.text_width(str)
            end
            d.draw_text(lx, y, str, color)
        end
    end,
})

-- ---------------------------------------------------------------------------
-- RichText: a single paragraph composed of styled text runs that flow and
-- wrap together. Used by the markdown renderer for mixed-style lines like
--   "Hello **world** and `code`"
-- where each run has its own font/style/color but they share one baseline.
--
-- A `run` is a table with these fields (all optional except `t`):
--   t       -- the text string for this run
--   font    -- size name (default: n.font or "ark12")
--   style   -- "regular" | "bold" | "italic" | "bold_italic"
--   color   -- theme token name, resolved via theme.color()
--   mono    -- if true, render in the Spleen bitmap family at the same
--              approximate size (used for inline `code` spans)
--   under   -- if true, draw an underline under the run (used for links)
--
-- Layout:
--   Words and the spaces between them are the wrap units. We never break a
--   single run mid-word unless the word itself is wider than the line.
--   Line height is the max y_advance of runs that contributed to the line,
--   so a line with an ark16 heading run will give the whole line room.
-- ---------------------------------------------------------------------------

-- Resolve the font size a run should render in. Code runs use the mono
-- font whose height is closest to the surrounding Ark size so baselines
-- stay aligned.
local MONO_FOR_AA = {
    ark10 = "tiny",
    ark12 = "mono",
    ark16 = "small",
}

local function run_font(run, base_font)
    if run.mono then
        return MONO_FOR_AA[base_font] or "tiny"
    end
    return run.font or base_font
end

-- Build a layout plan: a list of lines, each a list of pieces
--   { run_idx, text, x, w }
-- plus a computed line height. Stored on the node so draw can replay it
-- without re-measuring every frame.
local function layout_rich_text(n, max_w)
    local runs = n.runs or {}
    local base_font = n.font or "ark12"
    local lines = {}
    local cur_line = { pieces = {}, h = 0, w = 0 }

    local function push_line()
        if #cur_line.pieces == 0 and cur_line.h == 0 then
            -- empty-paragraph sentinel: use base font height so blank
            -- lines produce a visible gap instead of collapsing.
            theme.set_font(base_font, "regular")
            cur_line.h = theme.font_height()
        end
        lines[#lines + 1] = cur_line
        cur_line = { pieces = {}, h = 0, w = 0 }
    end

    for ri, run in ipairs(runs) do
        if run.newline then
            push_line()
        else
            local t = run.t or ""
            if t == "" then goto continue end
            local font = run_font(run, base_font)
            theme.set_font(font, run.style or "regular")
            local fh = theme.font_height()

            -- Split the run into alternating word/space tokens. We keep
            -- spaces as their own piece so they can live at the end of a
            -- line without forcing a wrap (a trailing space on a line is
            -- invisible; a leading space on the next line would cause a
            -- visible double-gap when the next run is another word).
            local tokens = {}
            for token in t:gmatch("%S+%s*") do
                tokens[#tokens + 1] = token
            end
            -- Handle strings that start with whitespace (gmatch above
            -- won't catch leading spaces).
            local lead = t:match("^%s+")
            if lead then
                table.insert(tokens, 1, lead)
            end

            for _, tok in ipairs(tokens) do
                theme.set_font(font, run.style or "regular")
                local tw = theme.text_width(tok)
                -- If we can't even fit the token on an empty line, break
                -- it character-by-character rather than disappear it.
                if tw > max_w and #cur_line.pieces == 0 then
                    local buf = ""
                    for i = 1, #tok do
                        local ch = tok:sub(i, i)
                        theme.set_font(font, run.style or "regular")
                        local test_w = theme.text_width(buf .. ch)
                        if test_w > max_w and buf ~= "" then
                            cur_line.pieces[#cur_line.pieces + 1] = {
                                run_idx = ri, text = buf,
                                x = cur_line.w, w = theme.text_width(buf),
                            }
                            cur_line.w = cur_line.w + theme.text_width(buf)
                            if fh > cur_line.h then cur_line.h = fh end
                            push_line()
                            buf = ch
                        else
                            buf = buf .. ch
                        end
                    end
                    if buf ~= "" then
                        theme.set_font(font, run.style or "regular")
                        cur_line.pieces[#cur_line.pieces + 1] = {
                            run_idx = ri, text = buf,
                            x = cur_line.w, w = theme.text_width(buf),
                        }
                        cur_line.w = cur_line.w + theme.text_width(buf)
                        if fh > cur_line.h then cur_line.h = fh end
                    end
                elseif cur_line.w + tw > max_w and #cur_line.pieces > 0 then
                    push_line()
                    -- Drop leading whitespace on the new line.
                    if tok:match("^%s+$") then
                        -- fully-blank token at line head: skip
                    else
                        theme.set_font(font, run.style or "regular")
                        cur_line.pieces[#cur_line.pieces + 1] = {
                            run_idx = ri, text = tok,
                            x = cur_line.w, w = tw,
                        }
                        cur_line.w = cur_line.w + tw
                        if fh > cur_line.h then cur_line.h = fh end
                    end
                else
                    cur_line.pieces[#cur_line.pieces + 1] = {
                        run_idx = ri, text = tok,
                        x = cur_line.w, w = tw,
                    }
                    cur_line.w = cur_line.w + tw
                    if fh > cur_line.h then cur_line.h = fh end
                end
            end
            ::continue::
        end
    end
    push_line()

    return lines
end

node.register("rich_text", {
    measure = function(n, max_w, max_h)
        local lines = layout_rich_text(n, max_w)
        n._lines = lines
        n._layout_w = max_w
        local total = 0
        for _, l in ipairs(lines) do total = total + l.h end
        return max_w, total
    end,

    draw = function(n, d, x, y, w, h)
        -- The scroll layout may redraw at a different width than measure
        -- was called with (e.g. scrollbar on/off). Re-layout when that
        -- happens so wrapping stays correct.
        if not n._lines or n._layout_w ~= w then
            n._lines = layout_rich_text(n, w)
            n._layout_w = w
        end

        local runs = n.runs or {}
        local base_font = n.font or "ark12"
        local default_color = theme.color(n.color or "TEXT")
        local cy = y

        for _, line in ipairs(n._lines) do
            for _, p in ipairs(line.pieces) do
                local run = runs[p.run_idx] or {}
                local font = run_font(run, base_font)
                theme.set_font(font, run.style or "regular")
                local fh = theme.font_height()
                -- Align runs to the line's common baseline: bigger runs
                -- sit lower so small inline text aligns under the ascender
                -- of the largest glyph in the line.
                local py = cy + line.h - fh
                local col = run.color and theme.color(run.color) or default_color
                d.draw_text(x + p.x, py, p.text, col)
                if run.under then
                    d.draw_hline(x + p.x, py + fh - 1, p.w, col)
                end
            end
            cy = cy + line.h
        end
    end,
})

-- ---------------------------------------------------------------------------
-- Button: clickable button with rounded border
-- ---------------------------------------------------------------------------

node.register("button", {
    focusable = true,

    -- Variants: "secondary" (default), "primary" (one filled action per
    -- screen; also n.primary = true) and "destructive" (red label, the
    -- caller confirms). 28 px tall, 34 px in Large text.
    measure = function(n, max_w, max_h)
        theme.set_font(n.font or "ark12", "bold")
        local tw = theme.text_width(n.label or "")
        return math.min(tw + 32, max_w), touch_floor(M().BTN_H)
    end,

    draw = function(n, d, x, y, w, h)
        local dl = DL()
        local focused = n._focused
        local variant = n.variant or (n.primary and "primary") or "secondary"
        local fg
        if variant == "primary" and not n.disabled then
            -- Accent with a slight fall toward the deep shade at the bottom.
            local top = dl.c("ACCENT")
            local bot = dl.mix(top, dl.c("ACCENT_DEEP"), 0.35)
            if focused then
                -- Focused primary: 2 px accent outer ring, a 2 px INK gap,
                -- then the accent fill inset. The gap reads as "selected"
                -- at a glance, where a plain filled button only reads as
                -- "the default action".
                dl.ring(d, x, y, w, h, 2, top, dl.c("INK"), 2)
                dl.vgrad(d, x + 4, y + 4, w - 8, h - 8, 1,
                    dl.mix(top, bot, 4 / h), dl.mix(top, bot, (h - 5) / h))
            else
                dl.vgrad(d, x, y, w, h, 2, top, bot)
            end
            fg = dl.c("ACCENT_INK")
        else
            if focused then
                dl.focus_box(d, x, y, w, h, 2)
            else
                dl.control(d, x, y, w, h, 2)
            end
            if n.disabled then fg = dl.c("MUTED")
            elseif variant == "destructive" then fg = dl.c("RED")
            else fg = dl.c("TEXT") end
        end
        theme.set_font(n.font or "ark12", "bold")
        local label = n.label or ""
        local tw = theme.text_width(label)
        d.draw_text(x + (w - tw) // 2, y + (h - theme.font_height()) // 2, label, fg)
    end,

    on_activate = function(n, key)
        play_sound("button")
        if n.on_press then n.on_press() end
        return "handled"
    end,
})

-- ---------------------------------------------------------------------------
-- Toggle: on/off switch with label
-- ---------------------------------------------------------------------------

node.register("toggle", {
    focusable = true,

    -- A list row with a switch on the right: 26 x 14 track, 10 px square
    -- knob with a 2 px gap all round. Focus is the row's S2 fill + ring.
    measure = function(n, max_w, max_h)
        theme.set_font("ark12")
        local label_w = n.label and (theme.text_width(n.label) + 16) or 0
        return math.min(math.max(label_w + 26 + 16, max_w), max_w), touch_floor(M().ROW_H)
    end,

    draw = function(n, d, x, y, w, h)
        local dl = DL()
        local focused = n._focused
        local on = n.value or false
        if focused then dl.focus_box(d, x, y, w, h, 2) end
        theme.set_font("ark12")
        if n.label then
            local fg = n.disabled and dl.c("MUTED") or dl.c("TEXT")
            -- Leave room for the 26 px track plus its margins so a long
            -- label ends in ".." instead of running under the switch.
            local label = text_util.truncate(n.label, w - 8 - 26 - 8 - 8)
            d.draw_text(x + 8, y + (h - theme.font_height()) // 2, label, fg)
        end
        local sw, sh = 26, 14
        local sx = x + w - sw - 8
        local sy = y + (h - sh) // 2
        local track = on and dl.c("ACCENT") or dl.c("LINE")
        if n.disabled then track = on and dl.c("ACCENT_DEEP") or dl.c("S2") end
        dl.box(d, sx, sy, sw, sh, 2, track)
        local kx = on and (sx + sw - 12) or (sx + 2)
        dl.box(d, kx, sy + 2, 10, 10, 1, on and dl.c("ACCENT_INK") or dl.c("MUTED"))
    end,

    on_activate = function(n, key)
        n.value = not n.value
        play_sound(n.value and "toggle_on" or "toggle_off")
        if n.on_change then n.on_change(n.value) end
        return "handled"
    end,
})

-- ---------------------------------------------------------------------------
-- TextInput: single-line text entry
-- ---------------------------------------------------------------------------

node.register("text_input", {
    focusable = true,

    -- 26 px field (32 in Large text): S1 with a 1 px LINE ring; focused
    -- or editing: S2 with the 2 px accent ring.
    measure = function(n, max_w, max_h)
        return max_w, touch_floor(M().FIELD_H)
    end,

    draw = function(n, d, x, y, w, h)
        local dl = DL()
        local focused = n._focused
        local editing = focused and focus_mod.editing
        if focused then
            dl.focus_box(d, x, y, w, h, 2)
        else
            dl.control(d, x, y, w, h, 2)
        end

        theme.set_font("ark12")
        local fh = theme.font_height()
        local tx = x + 6
        local ty = y + (h - fh) // 2
        local val = n.value or ""
        local cursor_pos = n._cursor or #val

        if val == "" and n.placeholder then
            -- The placeholder stays visible while editing an empty field
            -- (it names the destination in chat, issue #499); the cursor
            -- sits in front of it.
            d.draw_text(editing and (tx + 4) or tx, ty, n.placeholder,
                theme.color("TEXT_MUTED"))
            if editing then
                if math.floor(ez.system.millis() / 500) % 2 == 0 then
                    d.fill_rect(tx, ty, 2, fh, theme.color("ACCENT"))
                end
                invalidate()
            end
        else
            -- Secret fields (password = true or mask = true) draw one
            -- ASCII '*' per byte so neither the panel, a screenshot nor
            -- the remote tool's --text capture (which records the
            -- strings passed to draw_text) ever sees the value. Alt+Enter
            -- while editing sets n._reveal; it lives on the node, so any
            -- rebuild (set_state, leaving the screen) hides it again.
            local secret = (n.password or n.mask) and not n._reveal
            local display_val = secret and string.rep("*", #val) or val
            -- Scroll text if wider than field
            local avail = w - 12
            local full_w = theme.text_width(display_val)
            local scroll = 0
            if full_w > avail then
                -- Ensure cursor is visible
                local before_cursor = display_val:sub(1, cursor_pos)
                local cw = theme.text_width(before_cursor)
                scroll = math.max(0, cw - avail + 8)
            end

            d.set_clip_rect(x + 3, y, w - 6, h)
            d.draw_text(tx - scroll, ty, display_val, theme.color("TEXT"))
            d.clear_clip_rect()

            -- Cursor. Request the next frame so the blink keeps ticking
            -- even when the user is idle — otherwise the screen isn't
            -- redrawn between keystrokes and the cursor appears frozen
            -- at whichever half of the duty cycle the last draw hit.
            if editing then
                local before = display_val:sub(1, cursor_pos)
                local cx = tx - scroll + theme.text_width(before)
                local blink = math.floor(ez.system.millis() / 500) % 2 == 0
                if blink then
                    d.fill_rect(cx, ty, 2, fh, theme.color("ACCENT"))
                end
                invalidate()
            end
        end
    end,

    on_activate = function(n, key)
        if not focus_mod.editing then
            focus_mod.enter_edit()
            n._cursor = #(n.value or "")
            return "handled"
        end
    end,

    on_key = function(n, key)
        if not focus_mod.editing then return nil end

        local val = n.value or ""
        local cursor = n._cursor or #val

        if key.special == "ESCAPE" then
            focus_mod.exit_edit()
            return "handled"
        elseif key.alt and not key.shift and (key.character == "m" or key.character == "M") then
            -- Alt+M is the global screen-menu chord (issue #490). Leave
            -- edit mode and return nil so focus.handle_key passes it on
            -- to screen.handle_input, which opens the screen's menu.
            focus_mod.exit_edit()
            return nil
        elseif key.special == "UP" and focus_mod.index > 1 then
            -- Single-line field: UP has no line to move to, so leave edit
            -- mode and move focus to the previous node (in chat, the
            -- newest message bubble). Without this a screen that opens
            -- in edit mode traps keyboard navigation (issue #490).
            focus_mod.exit_edit()
            focus_mod.prev()
            invalidate()
            return "handled"
        elseif key.special == "ENTER" and key.alt and (n.password or n.mask) then
            -- Alt+Enter toggles reveal on secret fields. Not an Alt+letter
            -- chord: Alt+letter types digits/punctuation, which a
            -- passphrase may contain.
            n._reveal = not n._reveal
            invalidate()
            return "handled"
        elseif key.special == "ENTER" then
            focus_mod.exit_edit()
            if n.on_submit then n.on_submit(val) end
            return "handled"
        elseif key.special == "BACKSPACE" then
            -- Key events carry no repeat flag, so infer auto-repeat from
            -- timing: a BACKSPACE that arrives within BACK_REPEAT_MS of
            -- the previous one on this field is part of a held key.
            -- Only a fresh press on an empty field counts as "back", so
            -- holding Back to erase a message stops at the empty field
            -- instead of closing the screen (issue #487).
            local now = ez.system.millis() or 0
            local last = n._last_bs_ms
            n._last_bs_ms = now
            local repeating = last and (now - last) < BACK_REPEAT_MS
            if cursor > 0 then
                -- Erase a whole character / emoji cluster, not one byte.
                local keep = charset.prev_boundary(val, cursor)
                n.value = val:sub(1, keep) .. val:sub(cursor + 1)
                n._cursor = keep
                if n.on_change then n.on_change(n.value) end
                return "handled"
            end
            if repeating then return "handled" end
            -- Empty input: let the caller treat this as "back / cancel"
            -- so screens that auto-enter edit mode still have a keyboard
            -- exit path (the T-Deck has no Esc key).
            if n.on_empty_backspace then
                local r = n.on_empty_backspace()
                if r then return r end
            end
            -- Default: BACKSPACE on an empty field leaves edit mode and
            -- goes back. The physical back-arrow key sends BACKSPACE and
            -- the T-Deck has no Esc, so without this a screen that
            -- auto-enters edit mode (DM / channel compose) could never be
            -- left from the keyboard.
            focus_mod.exit_edit()
            return "pop"
        elseif key.special == "DELETE" then
            if cursor < #val then
                n.value = val:sub(1, cursor) .. val:sub(charset.next_boundary(val, cursor + 1))
                if n.on_change then n.on_change(n.value) end
            end
            return "handled"
        elseif key.special == "LEFT" then
            if cursor > 0 then n._cursor = charset.prev_boundary(val, cursor) end
            return "handled"
        elseif key.special == "RIGHT" then
            if cursor < #val then n._cursor = charset.next_boundary(val, cursor + 1) - 1 end
            return "handled"
        elseif key.special == "HOME" then
            n._cursor = 0
            return "handled"
        elseif key.special == "END" then
            n._cursor = #val
            return "handled"
        elseif key.character then
            local max = n.max_length or 256
            if #val + #key.character <= max then
                n.value = val:sub(1, cursor) .. key.character .. val:sub(cursor + 1)
                n._cursor = cursor + #key.character
                play_sound("type")
                if n.on_change then n.on_change(n.value) end
            end
            return "handled"
        end

        return nil
    end,
})

-- ---------------------------------------------------------------------------
-- Dropdown: collapsible select
-- ---------------------------------------------------------------------------

node.register("dropdown", {
    focusable = true,

    measure = function(n, max_w, max_h)
        theme.set_font("ark12")
        local touch_input = require("ezui.touch_input")
        local touch_floor = touch_input.touch_enabled()
            and touch_input.MIN_TARGET_H or 0
        local h = math.max(M().FIELD_H, touch_floor)
        if n._open then
            local items = n.options or {}
            local visible = math.min(#items, n.max_visible or 5)
            local row_h = M().ROW_H - 6
            if row_h < touch_floor then row_h = touch_floor end
            h = h + visible * row_h + 6
        end
        return max_w, h
    end,

    draw = function(n, d, x, y, w, h)
        local focused = n._focused
        local options = n.options or {}
        local selected = n.value or 1
        theme.set_font("ark12")
        local fh = theme.font_height()
        local touch_input = require("ezui.touch_input")
        local touch_floor = touch_input.touch_enabled()
            and touch_input.MIN_TARGET_H or 0
        local row_h = math.max(M().FIELD_H, touch_floor)
        -- Vertical text offset inside a row, used both for the header
        -- and each option in the expanded list. Recomputed from row_h
        -- so a touch-enlarged row centres its label instead of
        -- pinning it to y+4.
        local text_dy = math.floor((row_h - fh) / 2)

        -- Header: same field style as text_input, chevron on the right.
        local dl = DL()
        if focused then
            dl.focus_box(d, x, y, w, row_h, 2)
        else
            dl.control(d, x, y, w, row_h, 2)
        end
        local label = (options[selected] or "")
        if type(label) == "table" then label = label.label or "" end
        d.draw_text(x + 6, y + text_dy, label, dl.c("TEXT"))
        -- Down (closed) or up (open) chevron, 2 px stroke.
        local cx, cy = x + w - 16, y + row_h // 2 - 2
        for i = 0, 2 do
            local yy = n._open and (cy + 2 - i) or (cy + i)
            d.fill_rect(cx + i, yy, 2, 1, dl.c("MUTED"))
            d.fill_rect(cx + 6 - i, yy, 2, 1, dl.c("MUTED"))
        end

        -- Expanded list
        if n._open then
            local ly = y + row_h
            local visible = math.min(#options, n.max_visible or 5)
            local item_h = math.max(M().ROW_H - 6, touch_floor)
            local item_dy = math.floor((item_h - fh) / 2)
            local cursor = n._cursor or selected
            local scroll = n._scroll or 0

            -- Stash geometry for on_touch_down
            n._list_y = ly
            n._item_h = item_h
            n._visible = visible

            -- Option sheet: S2 with a 1 px LINE outline, current option
            -- marked with an accent check, cursor row as the focus box.
            dl.ring(d, x, ly + 2, w, visible * item_h + 2, 2, dl.c("LINE"), dl.c("S2"), 1)
            ly = ly + 3
            n._list_y = ly

            for i = 1, visible do
                local idx = i + scroll
                if idx > #options then break end
                local opt = options[idx]
                local lbl = type(opt) == "table" and opt.label or tostring(opt)
                local iy = ly + (i - 1) * item_h

                if idx == cursor then
                    dl.focus_box(d, x + 2, iy, w - 4, item_h, 2)
                end
                d.draw_text(x + 8, iy + item_dy, lbl, dl.c("TEXT"))
                if idx == selected then
                    dl.icon(d, "check", x + w - 24, iy + (item_h - 16) // 2, dl.c("ACCENT"))
                end
            end
        end
    end,

    on_activate = function(n, key)
        if n._open then
            -- Confirm selection
            n.value = n._cursor or n.value or 1
            n._open = false
            focus_mod.exit_edit()
            play_sound("select")
            if n.on_change then n.on_change(n.value) end
        else
            n._open = true
            n._cursor = n.value or 1
            n._scroll = 0
            -- Route all keys to the dropdown while open, and flag the
            -- screen manager so periodic rebuilds (see focus.editing
            -- gating) can't wipe the open state mid-interaction.
            focus_mod.enter_edit()
            play_sound("tap")
        end
        -- Open/close changes the dropdown's measured height (closed:
        -- one row; open: row + visible-options block). Force the host
        -- screen to remeasure right now so the expanded list pushes
        -- siblings (e.g. an underlying Continue button) downward
        -- instead of being painted over them. screen._rebuild handles
        -- the focus.editing case correctly because we've already
        -- toggled enter_edit / exit_edit above.
        local screen_mod = require("ezui.screen")
        local cur = screen_mod.peek and screen_mod.peek()
        if cur and cur._rebuild then cur:_rebuild() end
        screen_mod.invalidate()
        return "handled"
    end,

    on_key = function(n, key)
        if not n._open then return nil end
        local options = n.options or {}
        local cursor = n._cursor or 1
        local max_visible = n.max_visible or 5
        local scroll = n._scroll or 0

        if key.special == "UP" then
            if cursor > 1 then
                n._cursor = cursor - 1
                if n._cursor <= scroll then
                    n._scroll = math.max(0, scroll - 1)
                end
            end
            return "handled"
        elseif key.special == "DOWN" then
            if cursor < #options then
                n._cursor = cursor + 1
                if n._cursor > scroll + max_visible then
                    n._scroll = scroll + 1
                end
            end
            return "handled"
        elseif key.special == "ENTER" then
            -- focus.editing intercepts ENTER before on_activate, so we
            -- confirm the selection here directly.
            n.value = n._cursor or n.value or 1
            n._open = false
            focus_mod.exit_edit()
            play_sound("select")
            if n.on_change then n.on_change(n.value) end
            local screen_mod = require("ezui.screen")
            local cur = screen_mod.peek and screen_mod.peek()
            if cur and cur._rebuild then cur:_rebuild() end
            screen_mod.invalidate()
            return "handled"
        elseif key.special == "BACKSPACE" or key.special == "ESCAPE" then
            -- Cancel: close without changing the value. BACKSPACE is the
            -- on-device back-arrow key (there is no Esc key, issue #480);
            -- ESCAPE is the remote tool's synonym.
            n._open = false
            focus_mod.exit_edit()
            local screen_mod = require("ezui.screen")
            local cur = screen_mod.peek and screen_mod.peek()
            if cur and cur._rebuild then cur:_rebuild() end
            screen_mod.invalidate()
            return "handled"
        end
        return nil
    end,

    -- Touch: when the dropdown is open and the tap lands on an option
    -- row, update the cursor to that row and confirm immediately.
    -- When closed, on_activate handles the open (via the normal
    -- fire_activate path).
    on_touch_down = function(n, x, y)
        if not n._open then return end
        local ly = n._list_y or 0
        local item_h = n._item_h or 1
        local visible = n._visible or 0
        local scroll = n._scroll or 0
        if y >= ly then
            local row = math.floor((y - ly) / item_h) + 1
            if row >= 1 and row <= visible then
                local idx = row + scroll
                local options = n.options or {}
                if idx >= 1 and idx <= #options then
                    n.value = idx
                    n._open = false
                    focus_mod.exit_edit()
                    play_sound("select")
                    if n.on_change then n.on_change(n.value) end
                    local screen_mod = require("ezui.screen")
                    local cur = screen_mod.peek and screen_mod.peek()
                    if cur and cur._rebuild then cur:_rebuild() end
                    screen_mod.invalidate()
                end
            end
        end
    end,
})

-- ---------------------------------------------------------------------------
-- ListItem: a selectable row for use inside scrollable lists
-- ---------------------------------------------------------------------------

local ROW_TEXT_FIELDS = { "title", "subtitle", "trailing" }

local list_item_handler = {
    focusable = true,

    -- One row type: 28 px (one line) or 34 px (two lines), 34/46 in Large
    -- text. Optional icon tile, title (Ark 12), subtitle (Ark 10, muted),
    -- trailing value (muted) and a chevron when the row navigates. Focus
    -- is the S2 fill + 2 px accent ring. `destructive = true` colours the
    -- title red.
    measure = function(n, max_w, max_h)
        -- Titles are often peer names: keep them to printable ASCII.
        for _, k in ipairs(ROW_TEXT_FIELDS) do
            if type(n[k]) == "string" then n[k] = charset.ascii(n[k]) end
        end
        local h
        if n.compact then
            h = M().ROW_H - 6
        elseif n.subtitle then
            h = M().ROW2_H
        else
            h = M().ROW_H
        end
        if not n.touch_compact then h = touch_floor(h) end
        return max_w, h
    end,

    draw = function(n, d, x, y, w, h)
        local dl = DL()
        local focused = n._focused
        local disabled = n.disabled
        local compact = n.compact

        if focused and not disabled then
            dl.focus_box(d, x, y, w, h, 2)
        end

        local title_color = disabled and dl.c("MUTED")
            or (n.destructive and dl.c("RED")) or dl.c("TEXT")
        local sub_color = dl.c("MUTED")

        local lx = x + 8
        if not compact and n.icon then
            local ts = M().TILE
            if dl.has_icon(n.icon) then
                dl.icon_tile(d, n.icon, lx, y + (h - ts) // 2, false, ts)
                lx = lx + ts + 8
            elseif type(n.icon) == "table" and n.icon.sm then
                d.draw_png(lx + (ts - 16) // 2, y + (h - 16) // 2, n.icon.sm)
                lx = lx + ts + 8
            end
        end

        local rx = x + w - 8
        if n.radio ~= nil then
            -- One-of-N row: a radio mark replaces the chevron. Ring in
            -- CONTROL (accent when on), filled dot when this is the pick.
            local cx, cy = rx - 6, y + h // 2
            local on = n.radio == true
            local ring = on and dl.c("ACCENT") or (theme.color("CONTROL") or dl.c("MUTED"))
            d.draw_circle(cx, cy, 6, ring)
            d.draw_circle(cx, cy, 5, ring)
            if on then d.fill_circle(cx, cy, 3, dl.c("ACCENT")) end
            rx = rx - 18
        elseif n.on_press and not n.no_chevron and not disabled then
            dl.chevron(d, rx - 4, y + h // 2 - 2, focused and dl.c("ACCENT") or dl.c("MUTED"))
            rx = rx - 12
        end

        theme.set_font("ark12")
        local fh = theme.font_height()
        local sub_fh = 0
        if n.subtitle and not compact then
            theme.set_font("ark10")
            sub_fh = theme.font_height() + 2
            theme.set_font("ark12")
        end
        local ty = y + (h - fh - sub_fh) // 2

        if n.trailing then
            theme.set_font("ark12")
            local tr = n.trailing
            local tw = theme.text_width(tr)
            d.draw_text(rx - tw, y + (h - fh) // 2, tr, dl.c("MUTED"))
            rx = rx - tw - 8
        end

        theme.set_font("ark12")
        local title = n.title or ""
        local avail = rx - lx
        if theme.text_width(title) > avail then
            title = text_util.truncate(title, avail)
        end
        d.draw_text(lx, ty, title, title_color)

        if n.subtitle and not compact then
            theme.set_font("ark10")
            local sub = n.subtitle
            -- Keep clear of the radio mark; otherwise run to the edge.
            local sub_avail = (n.radio ~= nil and x + w - 26 or x + w - 8) - lx
            if theme.text_width(sub) > sub_avail then
                sub = text_util.truncate(sub, sub_avail)
            end
            d.draw_text(lx, ty + fh + 2, sub, sub_color)
        end
    end,

    on_activate = function(n, key)
        if n.disabled then
            play_sound("disabled")
            return "handled"
        end
        play_sound("tap")
        if n.on_press then n.on_press() end
        return "handled"
    end,
}
node.register("list_item", list_item_handler)

-- info_row: a list_item that draws identically but is not focusable, for
-- read-only values (sizes, counts) so trackball focus skips them.
node.register("info_row", {
    focusable = false,
    measure = list_item_handler.measure,
    draw = list_item_handler.draw,
})

-- ---------------------------------------------------------------------------
-- ProgressBar: horizontal progress indicator
-- ---------------------------------------------------------------------------

node.register("progress", {
    measure = function(n, max_w, max_h)
        return max_w, n.height or 6
    end,

    draw = function(n, d, x, y, w, h)
        local dl = DL()
        local pct = math.max(0, math.min(1, n.value or 0))
        local bg = theme.color(n.bg_color or "S2")
        local fg = theme.color(n.fg_color or "ACCENT")
        dl.box(d, x, y, w, h, 1, bg)
        local fill_w = math.floor(w * pct)
        if fill_w > 0 then
            dl.box(d, x, y, fill_w, h, 1, fg)
        end
    end,
})

-- ---------------------------------------------------------------------------
-- Slider: horizontal value slider with LEFT/RIGHT control
-- ---------------------------------------------------------------------------

-- Helper used by both the draw (to record the track rect for hit
-- testing) and the touch handlers (to map a touch x back to a value).
local function _slider_apply_x(n, screen_x)
    if not n._track_x or not n._track_w or n._track_w <= 0 then return end
    local min_val = n.min or 0
    local max_val = n.max or 255
    local pct = (screen_x - n._track_x) / n._track_w
    if pct < 0 then pct = 0 end
    if pct > 1 then pct = 1 end
    local value = min_val + pct * (max_val - min_val)
    -- Snap to the slider's step so e.g. an integer-only volume
    -- control doesn't end up at 73.41.
    local step = n.step
    if step and step > 0 then
        value = math.floor((value / step) + 0.5) * step
    else
        value = math.floor(value + 0.5)
    end
    if value < min_val then value = min_val end
    if value > max_val then value = max_val end
    if n.value ~= value then
        n.value = value
        if n.on_change then n.on_change(value) end
    end
end

node.register("slider", {
    focusable = true,

    -- A list row: label left, 4 px track with an accent fill, a 6 x 14
    -- knob with a 2 px ink gap, value in mono on the right.
    measure = function(n, max_w, max_h)
        return max_w, touch_floor(M().ROW_H)
    end,

    draw = function(n, d, x, y, w, h)
        local dl = DL()
        local focused = n._focused
        local min_val = n.min or 0
        local max_val = n.max or 255
        local value = math.max(min_val, math.min(max_val, n.value or min_val))
        local pct = (value - min_val) / math.max(1, max_val - min_val)
        local bg = dl.c("INK")
        if focused then
            dl.focus_box(d, x, y, w, h, 2)
            bg = dl.c("S2")
        end

        local track_x = x + 8
        if n.label then
            theme.set_font("ark12")
            d.draw_text(x + 8, y + (h - theme.font_height()) // 2, n.label, dl.c("TEXT"))
            track_x = x + 8 + theme.text_width(n.label) + 10
        end

        dl.font("mono")
        local val_str = tostring(math.floor(value))
        local val_w = math.max(theme.text_width(val_str), theme.text_width("255"))
        d.draw_text(x + w - 8 - theme.text_width(val_str),
            y + (h - theme.font_height()) // 2, val_str, dl.c("MUTED"))

        local track_r = x + w - 8 - val_w - 10
        local track_w = track_r - track_x
        if track_w < 20 then return end
        local track_h = 4
        local track_y = y + (h - track_h) // 2
        n._track_x = track_x
        n._track_w = track_w
        n._track_y = track_y
        n._track_h = track_h

        d.fill_rect(track_x, track_y, track_w, track_h, dl.c("LINE"))
        local fill_w = math.floor(track_w * pct)
        if fill_w > 0 then
            d.fill_rect(track_x, track_y, fill_w, track_h,
                focused and dl.c("ACCENT") or dl.c("ACCENT_DEEP"))
        end
        -- Knob with a 2 px gap in the row background.
        local kx = track_x + fill_w - 3
        local ky = y + (h - 14) // 2
        d.fill_rect(kx - 2, ky - 2, 10, 18, bg)
        dl.box(d, kx, ky, 6, 14, 1, focused and dl.c("ACCENT") or dl.c("TEXT"))
    end,

    on_key = function(n, key)
        if not n._focused then return nil end
        local min_val = n.min or 0
        local max_val = n.max or 255
        local step = n.step or math.max(1, math.floor((max_val - min_val) / 20))
        local value = n.value or min_val

        if key.special == "RIGHT" then
            n.value = math.min(max_val, value + step)
            if n.on_change then n.on_change(n.value) end
            return "handled"
        elseif key.special == "LEFT" then
            n.value = math.max(min_val, value - step)
            if n.on_change then n.on_change(n.value) end
            return "handled"
        end
        return nil
    end,

    -- Touch handlers consumed by the global touch_input bridge.
    -- on_touch_down jumps the value to wherever the finger landed
    -- (so a tap anywhere on the track snaps the thumb there);
    -- on_touch_drag streams subsequent positions for continuous
    -- adjustment.
    on_touch_down = function(n, x, y)
        _slider_apply_x(n, x)
    end,
    on_touch_drag = function(n, x, y, dx, dy)
        _slider_apply_x(n, x)
    end,
})

-- ---------------------------------------------------------------------------
-- StatusBar: battery + radio + time + node ID
-- ---------------------------------------------------------------------------

-- The global top bar (20 px, 26 px in Large text): back chevron and
-- title or the node name on the left, mesh count, Wi-Fi bars, battery and
-- clock on the right. Drawn by ezui.dl so screens that build their own
-- dl_top_bar look identical. Always opaque: no blending over wallpaper.
node.register("status_bar", {
    measure = function(n, max_w, max_h)
        return max_w, theme.STATUS_H
    end,

    draw = function(n, d, x, y, w, h)
        require("ezui.dl").draw_top_bar(d, x, y, w, h, n, n)
    end,
})

-- ---------------------------------------------------------------------------
-- TitleBar: the title and back chevron now live in the global top bar, so
-- this collapses to nothing unless a right-hand action string is given,
-- in which case it is a thin row with that text right-aligned in mono.
-- ---------------------------------------------------------------------------

node.register("title_bar", {
    measure = function(n, max_w, max_h)
        if not n.right then return max_w, 0 end
        theme.set_font("mono")
        return max_w, theme.font_height() + 3
    end,

    draw = function(n, d, x, y, w, h)
        if not n.right or h <= 0 then return end
        theme.set_font("mono")
        local rw = theme.text_width(n.right)
        d.draw_text(x + w - rw - 8, y + 1, n.right, theme.color("MUTED"))
        d.fill_rect(x, y + h - 1, w, 1, theme.color("LINE"))
    end,
})

-- ---------------------------------------------------------------------------
-- Spinner: animated loading indicator (rotating dots)
-- ---------------------------------------------------------------------------

node.register("spinner", {
    measure = function(n, max_w, max_h)
        local size = n.size or 12
        return size, size
    end,

    -- Four squares in a 2 x 2 block, one lit at a time (no circles: the
    -- design draws nothing antialiased).
    draw = function(n, d, x, y, w, h)
        local color = theme.color(n.color or "ACCENT")
        local dim_color = theme.color(n.dim_color or "S2")
        local speed = n.speed or 150
        local phase = math.floor(ez.system.millis() / speed) % 4
        local s = math.max(2, (math.min(w, h) - 2) // 2)
        local ox = x + (w - s * 2 - 2) // 2
        local oy = y + (h - s * 2 - 2) // 2
        local order = { { 0, 0 }, { 1, 0 }, { 1, 1 }, { 0, 1 } }
        for i = 1, 4 do
            local p = order[i]
            d.fill_rect(ox + p[1] * (s + 2), oy + p[2] * (s + 2), s, s,
                (i - 1) == phase and color or dim_color)
        end

        -- Keep the screen dirty so the animation actually advances.
        -- screen.render() is throttled by frame_interval so this doesn't
        -- redraw faster than the configured FPS.
        invalidate()
    end,
})

-- ---------------------------------------------------------------------------
-- SectionLabel: mono capitals in the accent with an optional count, the
-- header above a group of rows ("REPEATERS 1").
-- ---------------------------------------------------------------------------

node.register("section_label", {
    measure = function(n, max_w, max_h)
        theme.set_font("mono")
        return max_w, theme.font_height() + 8
    end,
    draw = function(n, d, x, y, w, h)
        theme.set_font("mono")
        DL().section_label(d, x + 8, y + h - theme.font_height() - 2, n.text or "", n.count)
    end,
})

-- ---------------------------------------------------------------------------
-- Tabs: segmented control for 2-3 views (or a strip for more). `items`
-- is a list of { label, count?, quiet? }; `value` is the active index.
-- LEFT/RIGHT switch while focused; on_change(index) fires on a switch.
-- ---------------------------------------------------------------------------

node.register("tabs", {
    focusable = true,
    measure = function(n, max_w, max_h)
        return max_w, touch_floor(M().FIELD_H)
    end,
    draw = function(n, d, x, y, w, h)
        local dl = DL()
        local items = n.items or {}
        local cnt = math.max(1, #items)
        local cur = n.value or 1
        local strip = n.strip or cnt > 3
        if not strip then
            -- Track: S1, or S2 in themes with an EDGE (light), where the
            -- active segment is the white one.
            dl.box(d, x + 4, y, w - 8, h, 2,
                theme.colors().EDGE and dl.c("S2") or dl.c("S1"))
        end
        local seg_w = (w - 8) // cnt
        -- Remembered for on_touch_up, which maps a tap to a segment.
        n._seg_x0, n._seg_w = x + 4, seg_w
        for i, it in ipairs(items) do
            local sx = x + 4 + (i - 1) * seg_w
            local active = i == cur
            local label = type(it) == "table" and it.label or tostring(it)
            if strip then
                theme.set_font("mono")
                label = label:upper()
            else
                theme.set_font("ark12", active and "bold" or "regular")
            end
            local fh = theme.font_height()
            if active and not strip then
                if n._focused then
                    dl.focus_box(d, sx + 2, y + 2, seg_w - 4, h - 4, 2)
                elseif theme.colors().EDGE then
                    -- Light: S2 is darker than the S1 track, which reads
                    -- as a recessed (unselected) segment. Mark the active
                    -- one with a white fill and an accent ring instead.
                    dl.ring(d, sx + 2, y + 2, seg_w - 4, h - 4, 2,
                        dl.c("ACCENT"), dl.c("S1"), 1)
                else
                    dl.box(d, sx + 2, y + 2, seg_w - 4, h - 4, 2, dl.c("S2"))
                end
            end
            local tw = theme.text_width(label)
            local cw = 0
            if type(it) == "table" and it.count and it.count > 0 then
                cw = dl.counter_width(it.count) + 4
            end
            if strip then theme.set_font("mono") else
                theme.set_font("ark12", active and "bold" or "regular") end
            local tx = sx + (seg_w - tw - cw) // 2
            local col = active and dl.c("TEXT") or dl.c("MUTED")
            if strip and active then col = dl.c("ACCENT") end
            d.draw_text(tx, y + (h - fh) // 2, label, col)
            if strip and active then
                d.fill_rect(tx, y + h - 2, tw, 2,
                    n._focused and dl.c("ACCENT") or dl.c("ACCENT_DEEP"))
            end
            if cw > 0 then
                dl.counter(d, tx + tw + 4, y + (h - M().COUNTER_H) // 2, it.count,
                    { quiet = it.quiet })
            end
        end
    end,
    on_key = function(n, key)
        if not n._focused then return nil end
        local cnt = #(n.items or {})
        local cur = n.value or 1
        local nxt = cur
        if key.special == "RIGHT" then nxt = math.min(cnt, cur + 1)
        elseif key.special == "LEFT" then nxt = math.max(1, cur - 1)
        else return nil end
        if nxt ~= cur then
            n.value = nxt
            play_sound("select")
            if n.on_change then n.on_change(nxt) end
        end
        return "handled"
    end,
    on_activate = function(n, key)
        return "handled"
    end,
    -- Tapping a segment selects it. Owning the touch (on_touch_down)
    -- keeps the bridge from treating the tap as a plain activate,
    -- which tabs ignore. A drag wider than a third of a segment is
    -- not a tap.
    on_touch_down = function(n, x, y) end,
    on_touch_up = function(n, x, y, dx, dy)
        if not n._seg_w or n._seg_w <= 0 then return end
        if math.abs(dx) > n._seg_w // 3 or math.abs(dy) > 12 then return end
        local cnt = #(n.items or {})
        local i = (x - n._seg_x0) // n._seg_w + 1
        if i < 1 or i > cnt or i == (n.value or 1) then return end
        n.value = i
        play_sound("select")
        if n.on_change then n.on_change(i) end
    end,
})

-- ---------------------------------------------------------------------------
-- Counter and Badge: inline indicators (numbers only / short words).
-- ---------------------------------------------------------------------------

node.register("counter", {
    measure = function(n, max_w, max_h)
        if not n.value or n.value <= 0 then return 0, 0 end
        return DL().counter_width(n.value), M().COUNTER_H
    end,
    draw = function(n, d, x, y, w, h)
        if not n.value or n.value <= 0 then return end
        DL().counter(d, x, y, n.value, { quiet = n.quiet })
    end,
})

node.register("badge", {
    measure = function(n, max_w, max_h)
        theme.set_font("mono")
        return theme.text_width((n.text or ""):upper()) + 6, theme.font_height() + 1
    end,
    draw = function(n, d, x, y, w, h)
        DL().badge(d, x, y, n.text or "", n.tone)
    end,
})

-- ---------------------------------------------------------------------------
-- EmptyState: centred icon tile, title (Ark 10 doubled) and one line of
-- muted body text.
-- ---------------------------------------------------------------------------

node.register("empty_state", {
    measure = function(n, max_w, max_h)
        -- Fill the offered height, but never more than the content area:
        -- inside ui.scroll the offer is effectively unbounded.
        -- n.h pins the height so callers can stack actions below it.
        if n.h then return max_w, math.min(n.h, max_h or n.h) end
        if theme.M.COMPACT then
            theme.set_font("ark10")
            return max_w, 2 * theme.font_height() + 10
        end
        local cap = theme.SCREEN_H - theme.M.TOP_H - theme.M.HINT_H
        -- 90 px floor, unless the panel's content area is shorter
        -- (compact panels); draw() then drops the icon tile.
        return max_w, math.min(cap, math.max(90, math.min(max_h or 90, cap)))
    end,
    draw = function(n, d, x, y, w, h)
        local dl = DL()
        local ts = 36
        theme.set_font("ark10", "bold")
        local tfh = theme.font_height()
        theme.set_font("ark10")
        local bfh = theme.font_height()
        local text_h = tfh + (n.body and (4 + bfh) or 0)
        -- Compact panels, or a slot too short for the icon tile: text
        -- only. (Inside a scroll the offered height can exceed what is
        -- visible, so compact panels drop the tile unconditionally.)
        if theme.M.COMPACT or ts + 10 + text_h > h then ts = 0 end
        local total = (ts > 0 and ts + 10 or 0) + text_h
        local cy = y + math.max(0, (h - total) // 2)
        if ts > 0 then
            local tx = x + (w - ts) // 2
            dl.box(d, tx, cy, ts, ts, 5, dl.c("S2"))
            dl.icon(d, n.icon or "search", tx + 10, cy + 10, dl.c("ACCENT"))
            cy = cy + ts + 10
        end
        theme.set_font("ark10", "bold")
        local t = n.title or ""
        d.draw_text(x + (w - theme.text_width(t)) // 2, cy, t, dl.c("TEXT"))
        if n.body then
            cy = cy + tfh + 4
            theme.set_font("ark10")
            local b = n.body
            if theme.text_width(b) > w - 16 then b = text_util.truncate(b, w - 16) end
            d.draw_text(x + (w - theme.text_width(b)) // 2, cy, b, dl.c("MUTED"))
        end
    end,
})

-- ---------------------------------------------------------------------------
-- Constructor helpers (shorthand for creating node tables)
-- ---------------------------------------------------------------------------

--- Construct a text node; value is the displayed string.
--- @param props Options including font and theme color token
--- @return Node table (props is modified in place)
--- @function text(value, props)
function W.text(value, props)
    props = props or {}
    props.type = "text"
    props.value = value
    return props
end

--- Construct a focusable button; on_press runs when activated.
--- @param props Options including on_press, disabled, variant and grow
--- @return Node table (props is modified in place)
--- @function button(label, props)
function W.button(label, props)
    props = props or {}
    props.type = "button"
    props.label = label
    return props
end

--- Toggle.
--- @function toggle(label, value, props)
function W.toggle(label, value, props)
    props = props or {}
    props.type = "toggle"
    props.label = label
    props.value = value
    return props
end

--- Construct an editable field with value, placeholder and on_change.
--- @param props Field options; value defaults to an empty string
--- @return Node table
--- @function text_input(props)
function W.text_input(props)
    props = props or {}
    props.type = "text_input"
    if not props.value then props.value = "" end
    return props
end

--- Dropdown.
--- @function dropdown(options, props)
function W.dropdown(options, props)
    props = props or {}
    props.type = "dropdown"
    props.options = options
    if not props.value then props.value = 1 end
    return props
end

--- Construct a focusable row with title, subtitle, icon and on_press.
--- Set `radio = true|false` for one option of a one-of-N list with
--- descriptions: the row then draws a radio mark instead of a chevron.
--- @param props Row options; disabled prevents activation
--- @return Node table
--- @function list_item(props)
function W.list_item(props)
    props = props or {}
    props.type = "list_item"
    return props
end

--- Read-only row drawn like list_item (title + subtitle/trailing) but
--- skipped by focus navigation.
--- @param props Row options (title, subtitle, trailing, icon)
--- @return Node table
--- @function info_row(props)
function W.info_row(props)
    props = props or {}
    props.type = "info_row"
    return props
end

--- Progress.
--- @function progress(value, props)
function W.progress(value, props)
    props = props or {}
    props.type = "progress"
    props.value = value
    return props
end

--- Status bar.
--- @function status_bar(props)
function W.status_bar(props)
    props = props or {}
    props.type = "status_bar"
    return props
end

--- Title bar.
--- @function title_bar(title, props)
function W.title_bar(title, props)
    props = props or {}
    props.type = "title_bar"
    props.title = title
    return props
end

--- Spinner.
--- @function spinner(props)
function W.spinner(props)
    props = props or {}
    props.type = "spinner"
    return props
end

--- Slider.
--- @function slider(props)
function W.slider(props)
    props = props or {}
    props.type = "slider"
    return props
end

--- Section label.
--- @function section_label(text, props)
function W.section_label(text, props)
    props = props or {}
    props.type = "section_label"
    props.text = text
    return props
end

--- Body text inset from the screen edge like list rows. Wraps by default.
--- Use it for explanations and status lines between rows, instead of a
--- bare text node, which draws at x = 0 against the bezel.
--- props: color (theme token, default TEXT), font (default ark12),
--- wrap (default true), pad (vertical padding, default theme.SP.s // 2).
--- @function paragraph(text, props)
function W.paragraph(text, props)
    props = props or {}
    local v = props.pad or (theme.SP.s // 2)
    local h = theme.SP.m
    local t = {
        type = "text", value = text or "",
        wrap = props.wrap ~= false,
        color = props.color or "TEXT",
        font = props.font or "ark12",
        style = props.style,
        plain = true,
    }
    return { type = "padding", pad = { v, h, v, h }, children = { t } }
end

-- ---------------------------------------------------------------------------
-- Settings building blocks. Settings screens are lists of sections, each a
-- header followed by rows, help text and status lines. These constructors
-- fix the insets and fonts so every settings screen lines up the same way:
--   * row controls (toggle, slider, list_item, info_row) run full width so
--     their focus box spans the screen like a menu row;
--   * boxed fields (dropdown, text_input, button) sit inset by SP.m - 2 so
--     their border does not touch the bezel;
--   * help and status text start at SP.m, the x of the row labels.
-- ---------------------------------------------------------------------------

-- Node types that draw a bordered box and therefore get a side inset.
local BOXED = { dropdown = true, text_input = true, button = true, tabs = true }

--- Section header for a settings screen: a section_label (mono capitals
--- in the accent, optional props.count) with SP.s extra space above, so
--- it separates from the help text of the section before it.
--- @function section(title, props)
function W.section(title, props)
    return { type = "padding", pad = { theme.SP.s, 0, 0, 0 },
             children = { W.section_label(title, props) } }
end

--- Wrap one settings control. Row controls are returned unchanged (full
--- width); boxed fields (dropdown, text_input, button, tabs) get a side
--- inset of SP.m - 2 and SP.s above and below. props.gap adds extra
--- space above the row (pixels).
--- @param child Node table (toggle, slider, dropdown, list_item, ...)
--- @return Node table
--- @function setting_row(child, props)
function W.setting_row(child, props)
    props = props or {}
    local top = props.gap or 0
    if child and BOXED[child.type] then
        local h = theme.SP.m - 2
        local v = theme.SP.s
        return { type = "padding", pad = { v + top, h, v, h }, children = { child } }
    end
    if top > 0 then
        return { type = "padding", pad = { top, 0, 0, 0 }, children = { child } }
    end
    return child
end

--- Explanation under a setting: muted text, wrapped, inset like the row
--- labels. Same face as the row labels so it scales with Large text.
--- props: color (default TEXT_MUTED), font (default ark12).
--- @function setting_help(text, props)
function W.setting_help(text, props)
    props = props or {}
    local h = theme.SP.m
    local t = {
        type = "text", value = text or "",
        wrap = true,
        color = props.color or "TEXT_MUTED",
        font = props.font or "ark12",
        plain = true,
    }
    return { type = "padding", pad = { theme.SP.s // 2, h, theme.SP.s, h }, children = { t } }
end

--- A one-line or wrapped status message in a settings screen ("Connected",
--- "Scanning...", an error). color is a theme token, default TEXT_MUTED;
--- use ACCENT for success, AMBER for warnings, RED for errors.
--- props: font (default ark12), wrap (default true).
--- @function setting_status(text, color, props)
function W.setting_status(text, color, props)
    props = props or {}
    local h = theme.SP.m
    local v = theme.SP.s // 2
    local t = {
        type = "text", value = text or "",
        wrap = props.wrap ~= false,
        color = color or "TEXT_MUTED",
        font = props.font or "ark12",
        plain = true,
    }
    return { type = "padding", pad = { v, h, v, h }, children = { t } }
end

--- Tabs.
--- @function tabs(items, props)
function W.tabs(items, props)
    props = props or {}
    props.type = "tabs"
    props.items = items
    props.value = props.value or 1
    return props
end

--- Counter.
--- @function counter(value, props)
function W.counter(value, props)
    props = props or {}
    props.type = "counter"
    props.value = value
    return props
end

--- Badge.
--- @function badge(text, props)
function W.badge(text, props)
    props = props or {}
    props.type = "badge"
    props.text = text
    return props
end

--- Empty state.
--- @function empty_state(props)
function W.empty_state(props)
    props = props or {}
    props.type = "empty_state"
    return props
end

--- Key-hint bar: { { "enter", "open" }, { "back", "back" }, { "Alt+M", "actions" } }.
--- @function hint_bar(hints, props)
function W.hint_bar(hints, props)
    props = props or {}
    props.type = "dl_hint_bar"
    props.hints = hints
    return props
end

--- Rich text.
--- @function rich_text(runs, props)
function W.rich_text(runs, props)
    props = props or {}
    props.type = "rich_text"
    props.runs = runs
    return props
end

return W
