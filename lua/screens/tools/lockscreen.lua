-- The session lockscreen overlay (issue #119). Pushed on top of the
-- screen stack by `services.lockscreen.lock()`. While this screen is
-- on top, the global key path treats it as an exclusive consumer:
-- nothing underneath sees keypresses, and there is no way to dismiss
-- the screen except by entering the right PIN / passphrase.
--
-- The screen knows its mode from `services.lockscreen.get_mode()` so
-- the layout adapts to PIN (dots + numeric input) or passphrase
-- (plain text input).

local ui   = require("ezui")
local lock = require("services.lockscreen")

local Lockscreen = { title = "Screen lock", no_restore = true, no_back = true }

function Lockscreen.initial_state()
    return {
        input      = "",
        message    = nil,
        is_error   = false,
        busy       = false,
        cooldown_label = nil,
    }
end

-- PIN progress: one "*" per typed digit, padded with "_" up to the
-- 4-digit minimum so the field reads as a PIN entry even when empty.
local function dot_string(len)
    local slots = math.max(4, len)
    return (string.rep("* ", len) .. string.rep("_ ", slots - len)):sub(1, -2)
end

function Lockscreen:_update_cooldown_label()
    local rem = lock.cooldown_remaining()
    local label = nil
    if rem > 0 then
        label = string.format("Wait %ds before next attempt",
                              math.ceil(rem / 1000))
    end
    if label ~= self._state.cooldown_label then
        self:set_state({ cooldown_label = label })
    end
end

function Lockscreen:on_enter()
    -- Force a periodic rebuild so the cooldown countdown ticks down
    -- visibly. The screen.lua main loop redraws at 30 FPS but state
    -- changes are what trigger rebuilds, so we schedule a timer.
    -- The chain stops once another screen is on top and is restarted
    -- here on resume. The generation counter retires a chain whose next
    -- timer was still pending when the overlay closed, so a quick
    -- overlay cannot leave two chains running.
    self._tick_gen = (self._tick_gen or 0) + 1
    local gen = self._tick_gen
    local function tick()
        if gen == self._tick_gen and require("ezui.screen").peek() == self then
            self:_update_cooldown_label()
            ez.system.set_timer(500, tick)
        end
    end
    ez.system.set_timer(500, tick)
end

function Lockscreen:build(state)
    local mode = lock.get_mode()
    local items = {}

    -- Lock tile, then the prompt, in the empty-state style.
    items[#items + 1] = ui.empty_state({
        icon = "lock", title = "Screen lock",
        body = mode == "pin" and "Enter your screen lock PIN"
            or "Enter your screen lock passphrase",
    })

    if mode == "pin" then
        -- PIN: show dots above the input. The input itself is a
        -- numeric text_input; for the v1 we render as text and rely
        -- on the user to type digits via alt+letter.
        items[#items + 1] = ui.padding({ 4, 12, 12, 12 },
            ui.text_widget(dot_string(#(state.input or "")),
                { color = "ACCENT" }))
    end

    items[#items + 1] = ui.padding({ 0, 12, 8, 12 },
        ui.text_input({
            value = state.input or "",
            password = true,
            placeholder = mode == "pin" and "PIN" or "passphrase",
            -- Use set_state so each keystroke rebuilds the dot
            -- indicator above; mutating state.input directly leaves
            -- the dot count frozen until something else forces a
            -- redraw.
            on_change = function(v) self:set_state({ input = v }) end,
        }))

    if state.message then
        items[#items + 1] = ui.padding({ 0, 12, 8, 12 },
            ui.text_widget(state.message,
                { wrap = true,
                  color = state.is_error and "ERROR" or "ACCENT" }))
    end

    if state.cooldown_label then
        items[#items + 1] = ui.padding({ 0, 12, 8, 12 },
            ui.text_widget(state.cooldown_label,
                { wrap = true, color = "ERROR" }))
    end

    items[#items + 1] = ui.padding({ 4, 12, 12, 12 },
        ui.button("Unlock", {
            on_press = function() self:_try() end,
        }))

    return ui.vbox({ gap = 0, bg = "BG" }, {
        -- No title bar with a back arrow -- there is no escape route.
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, items)),
        ui.hint_bar({ { "enter", "unlock" } }),
    })
end

function Lockscreen:_try()
    if self._state.busy then return end
    self:set_state({ busy = true, message = "Checking...", is_error = false })
    local ok, err = lock.try_unlock(self._state.input or "")
    self._state.busy = false
    if ok then
        -- Pop ourselves off the stack. Caller doesn't need to do
        -- anything special; the underlying screens resume.
        require("ezui.screen").pop()
        return
    end
    -- Wipe the typed value so a shoulder-surfer can't recover it.
    self:set_state({
        busy     = false,
        message  = err == "cooldown" and "Slow down" or "Wrong",
        is_error = true,
        input    = "",
    })
end

function Lockscreen:handle_key(key)
    -- ENTER submits even without focusing the button, since the user
    -- is typing into the input field above.
    local focus_mod = require("ezui.focus")
    if key.special == "ENTER" then
        if not focus_mod.editing then
            -- Edge case: focus moved off the field. Pull it back
            -- without losing typed input.
        end
        self:_try()
        return "consumed"
    end
    -- Block BACK / ESCAPE -- there is no exit path here.
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then
        if not focus_mod.editing then
            return "consumed"
        end
        -- Inside the text input, BACKSPACE deletes a character. Let
        -- the text_input handle it normally.
    end
    return nil
end

return Lockscreen
