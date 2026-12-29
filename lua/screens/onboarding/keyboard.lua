-- Onboarding step -- keyboard primer (issue #546).
--
-- The T-Deck keyboard has no number row, Ctrl, Esc or Tab, so new users
-- need three facts before anything else: numbers and most punctuation
-- are Alt + letter, the back-arrow key (Backspace) goes back, and Alt+M
-- opens the actions menu of the current screen. A try-it field lets the
-- user type Alt+letter and see the digit appear. Nothing is persisted.

local ui = require("ezui")
local M  = require("screens.onboarding")

local PATH = "screens.onboarding.keyboard"

local Keyboard = { title = "Keyboard", no_restore = true, text_entry = true }

function Keyboard.initial_state()
    return { value = "" }
end

function Keyboard:build(state)
    local function fact(key, text)
        return ui.hbox({ gap = 8 }, {
            ui.text_widget(key, { color = "ACCENT", font = "mono" }),
            ui.text_widget(text, { color = "TEXT", font = "ark12", wrap = true, grow = 1 }),
        })
    end
    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("Keyboard", { back = true, right = M.progress_label(PATH) }),
        ui.scroll({ grow = 1 },
            ui.padding({ 10, 12, 10, 12 },
                ui.vbox({ gap = 6 }, {
                    fact("Alt+W", "Numbers and most symbols: hold alt and press the letter"),
                    fact("Back ", "The back-arrow key goes back or cancels"),
                    fact("Alt+M", "Actions for the current screen"),
                    fact("Ball ", "Roll to move, press to select"),
                    ui.padding({ 6, 0, 0, 0 },
                        ui.text_widget("TRY IT: TYPE ALT+W, ALT+E, ALT+R",
                            { color = "ACCENT", font = "ark12" })),
                    ui.text_input({
                        value = state.value or "",
                        placeholder = "123",
                        on_change = function(v) state.value = v end,
                        on_submit = function() M.advance(PATH) end,
                    }),
                    ui.padding({ 8, 0, 0, 0 },
                        ui.button("Continue", {
                            on_press = function() M.advance(PATH) end,
                        })
                    ),
                })
            )
        ),
        ui.hint_bar({ { "enter", "next" }, { "back", "back" } }),
    })
end

function Keyboard:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then return "pop" end
    return nil
end

return Keyboard
