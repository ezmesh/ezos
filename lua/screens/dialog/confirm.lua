-- Generic confirm dialog. Pushed by ezui.dialog.confirm({ ... }, on_ok, on_cancel).
--
-- Two buttons (one primary destructive, one cancel) plus a wrapped
-- body line. Designed for "leave without saving?", "delete this
-- file?", "rollback firmware?" style prompts; not for in-place
-- yes/no questions where the answer is followed by more screens
-- (those should branch from a menu instead).

local ui         = require("ezui")
local screen_mod = require("ezui.screen")
local sheet      = require("screens.dialog.sheet")

-- Drawn as a sheet over the caller (see screens.dialog.sheet), so the
-- screen manager must not draw its own top bar over the backdrop.
local M = { title = "Confirm", fullscreen = true, back_hint = false, no_restore = true }

local DESTRUCTIVE = {
    delete = true, remove = true, forget = true, discard = true,
    erase = true, format = true, reset = true, clear = true,
    wipe = true, overwrite = true, uninstall = true, block = true,
}

local function default_variant(label)
    local word = tostring(label or ""):match("^%s*(%a+)")
    return (word and DESTRUCTIVE[word:lower()]) and "destructive" or "primary"
end

function M.initial_state(opts, on_ok, on_cancel)
    opts = opts or {}
    return {
        title        = opts.title or "Confirm",
        message      = opts.message or "Are you sure?",
        ok_label     = opts.ok_label or "OK",
        cancel_label = opts.cancel_label or "Cancel",
        -- "destructive" (red label) or "primary" (accent fill). When the
        -- caller doesn't say, an OK label naming a destructive verb
        -- (Delete, Forget, Discard...) gets red; everything else primary.
        ok_variant   = opts.ok_variant or default_variant(opts.ok_label),
        on_ok        = on_ok,
        on_cancel    = on_cancel,
    }
end

-- Initial focus. Destructive confirms focus Cancel (the safe choice,
-- matching the board's forget sheet: Cancel focused, Forget red); every
-- other confirm focuses the primary OK, so the one filled button is also
-- the focused one and the two never compete for "selected". Runs before
-- the first rebuild, which keeps an in-range focus.index.
function M:on_enter(resumed)
    if resumed then return end
    require("ezui.focus").index = (self._state.ok_variant == "destructive") and 1 or 2
end

function M:build(state)
    self.title = state.title or "Confirm"
    -- Cancel comes first (left) in both variants; on_enter picks focus.
    local buttons = ui.hbox({ gap = 8 }, {
        ui.spacer({ grow = 1 }),
        ui.button(state.cancel_label, {
            on_press = function()
                screen_mod.pop()
                if state.on_cancel then state.on_cancel() end
            end,
        }),
        ui.button(state.ok_label, {
            variant = state.ok_variant,
            on_press = function()
                -- Pop first so on_ok sees the caller on top; a screen
                -- pushed from on_ok must not stack over this dialog.
                screen_mod.pop()
                if state.on_ok then state.on_ok() end
            end,
        }),
    })
    return sheet.wrap(ui.vbox({ gap = 0 }, {
        ui.text_widget(state.title, { font = "ark12", style = "bold",
            color = "TEXT", wrap = true }),
        ui.padding({ 4, 0, 12, 0 },
            ui.text_widget(state.message, { font = "ark10",
                color = "TEXT_MUTED", wrap = true })),
        buttons,
    }), { { "left/right", "switch" }, { "enter", "select" }, { "back", "cancel" } })
end

function M:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then
        if self._state.on_cancel then self._state.on_cancel() end
        return "pop"
    end
    -- The two buttons sit side by side and the hint bar promises
    -- left/right to switch; the focus chain only moves on UP/DOWN.
    if key.special == "LEFT" or key.special == "RIGHT" then
        local focus = require("ezui.focus")
        if key.special == "LEFT" then focus.prev() else focus.next() end
        require("ezui.screen").invalidate()
        return "handled"
    end
    return nil
end

return M
