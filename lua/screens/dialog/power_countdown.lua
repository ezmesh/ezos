-- Auto power off countdown (issue #375).
--
-- Pushed by services.power when the battery has stayed at or below the
-- user's auto power off level for two polls. Counts down once a second;
-- any key (or the Cancel button) cancels, which snoozes auto power off
-- for a few minutes. Reaching zero calls services.power_off.run().
-- Plugging in a charger during the countdown cancels it too.

local ui         = require("ezui")
local screen_mod = require("ezui.screen")
local sheet      = require("screens.dialog.sheet")

local M = { title = "Battery empty", fullscreen = true, back_hint = false, no_restore = true }

function M.initial_state(opts)
    opts = opts or {}
    return {
        left      = opts.seconds or 20,
        pct       = opts.pct,
        on_cancel = opts.on_cancel,
        on_fire   = opts.on_fire,
    }
end

-- Leave the screen and run `fn` once; later ticks and keys see `done`.
local function finish(self, fn)
    local st = self._state
    if st.done then return end
    st.done = true
    if screen_mod.stack and screen_mod.stack[#screen_mod.stack] == self then
        screen_mod.pop()
    end
    if fn then fn() end
end

function M:on_enter()
    if self._ticking then return end
    self._ticking = true
    local function tick()
        local st = self._state
        if st.done then return end
        if ez.system.is_charging and ez.system.is_charging() then
            finish(self, st.on_cancel)
            return
        end
        if st.left <= 1 then
            finish(self, st.on_fire)
            return
        end
        self:set_state({ left = st.left - 1 })
        ez.system.set_timer(1000, tick)
    end
    ez.system.set_timer(1000, tick)
end

function M:build(state)
    -- Leave the percentage out when the gauge did not report one.
    local msg = (state.pct and ("Battery at " .. state.pct .. "%. ") or "") ..
        "Saving and powering off in " .. state.left ..
        " s. Press any key to cancel."
    return sheet.wrap(ui.vbox({ gap = 0 }, {
        ui.text_widget("Battery empty", { font = "ark12", style = "bold",
            color = "TEXT", wrap = true }),
        ui.padding({ 4, 0, 12, 0 },
            ui.text_widget(msg, { font = "ark10", color = "TEXT_MUTED",
                wrap = true })),
        ui.hbox({ gap = 8 }, {
            ui.spacer({ grow = 1 }),
            ui.button("Cancel", {
                on_press = function() finish(self, self._state.on_cancel) end,
            }),
            ui.button("Off now", {
                variant = "destructive",
                on_press = function() finish(self, self._state.on_fire) end,
            }),
        }),
    }), { { "enter", "select" }, { "back", "cancel" } })
end

-- Keys the focused buttons don't consume (Back, letters) cancel.
function M:handle_key(key)
    finish(self, self._state.on_cancel)
    return "handled"
end

function M:on_exit()
    -- Popped by something else (e.g. a screen reset): treat as cancel so
    -- the power service doesn't think a countdown is still showing.
    finish(self, self._state.on_cancel)
end

return M
