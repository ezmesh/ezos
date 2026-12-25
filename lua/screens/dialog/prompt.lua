-- Prompt screen: single-line text input with title + message.
--
-- Callbacks arrive through `state.on_submit(value)` / `state.on_cancel()`
-- which the dialog module sets up when pushing the screen. ENTER runs
-- on_submit and pops; BACKSPACE on an empty field (or the physical
-- back key at any time) runs on_cancel and pops.
--
-- The input row is a custom node so we can control the caret/blink
-- directly and keep the screen's event loop simple — no focus + edit
-- mode dance is needed for a dialog that's always editing.

local ui       = require("ezui")
local theme    = require("ezui.theme")
local node_mod = require("ezui.node")
local dl       = require("ezui.dl")
local sheet    = require("screens.dialog.sheet")

-- Drawn as a sheet over the caller (screens.dialog.sheet).
local Prompt = { title = "Prompt", text_entry = true, fullscreen = true, back_hint = false, no_restore = true }

local INPUT_FONT = "ark12"

-- Field in the focused style: S2 fill with a 2 px accent ring, stepped
-- corners, FIELD_H tall (26 px, 32 px in Large text).
if not node_mod.handler("prompt_input") then
    node_mod.register("prompt_input", {
        measure = function(n, max_w, max_h)
            return max_w, theme.M.FIELD_H
        end,
        draw = function(n, d, x, y, w, h)
            dl.focus_box(d, x, y, w, h, 2)
            theme.set_font(INPUT_FONT)
            local fh = theme.font_height()
            local tx = x + 6
            local ty = y + (h - fh) // 2
            local avail = w - 14
            local value = n.value or ""
            -- Secret prompts draw '*' per byte so screenshots and the
            -- remote --text capture never contain the value.
            if n.password and not n.reveal then
                value = string.rep("*", #value)
            end
            -- Show the tail of long values so the caret stays visible.
            local shown = value
            while #shown > 0 and theme.text_width(shown) > avail do
                shown = shown:sub(2)
            end
            if value == "" and n.placeholder and n.placeholder ~= "" then
                d.draw_text(tx, ty, dl.ascii(n.placeholder), dl.c("MUTED"))
            else
                d.draw_text(tx, ty, shown, dl.c("TEXT"))
            end
            -- Blinking 2 px caret; invalidate so the blink keeps ticking.
            if (ez.system.millis() // 500) % 2 == 0 then
                local cx = tx + theme.text_width(shown)
                d.fill_rect(cx, ty, 2, fh, dl.c("ACCENT"))
            end
            require("ezui.screen").invalidate()
        end,
    })
end

function Prompt:build(state)
    local items = {
        ui.text_widget(state.title or "Prompt", { font = "ark12",
            style = "bold", color = "TEXT", wrap = true }),
    }
    if state.message and state.message ~= "" then
        items[#items + 1] = ui.padding({ 4, 0, 0, 0 },
            ui.text_widget(state.message, {
                font = "ark10", color = "TEXT_MUTED", wrap = true,
            }))
    end
    items[#items + 1] = ui.padding({ 8, 0, 0, 0 }, {
        type        = "prompt_input",
        value       = state.value or "",
        placeholder = state.placeholder,
        password    = state.password,
        reveal      = state.reveal,
    })
    local hints = { { "enter", "confirm" }, { "back", "delete / cancel" } }
    if state.password then
        hints[#hints + 1] = { "alt+enter", state.reveal and "hide" or "show" }
    end
    return sheet.wrap(ui.vbox({ gap = 0 }, items), hints)
end

function Prompt:handle_key(key)
    local state = self._state

    if key.special == "ENTER" and key.alt and state.password then
        self:set_state({ reveal = not state.reveal })
        return "handled"
    elseif key.special == "ENTER" then
        local value = state.value or ""
        local cb = state.on_submit
        -- Pop first so the callback runs with the dialog already off
        -- the screen stack — callers usually set status on the caller
        -- screen's state, and we want that reflected on the next frame.
        require("ezui.screen").pop()
        if cb then cb(value) end
        return "handled"
    elseif key.special == "BACKSPACE" then
        if state.value and #state.value > 0 then
            state.value = state.value:sub(1, -2)
            self:set_state({})
            return "handled"
        end
        -- Empty input + BACKSPACE cancels the dialog.
        local cb = state.on_cancel
        require("ezui.screen").pop()
        if cb then cb() end
        return "handled"
    elseif key.character then
        state.value = (state.value or "") .. key.character
        self:set_state({})
        return "handled"
    end
    return nil
end

return Prompt
