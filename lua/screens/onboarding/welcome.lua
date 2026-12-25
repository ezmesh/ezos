-- Onboarding step 1 -- welcome.
--
-- One screen of prose and a Begin button (ENTER or a tap advances).
-- BACKSPACE/ESC are deliberately
-- suppressed: until the user commits the required steps, this screen
-- guards the desktop from being reached.

local ui  = require("ezui")
local M   = require("screens.onboarding")

local PATH = "screens.onboarding.welcome"

local Welcome = { title = "Welcome", no_restore = true, no_back = true }

function Welcome:build(state)
    local body =
        "ezOS is the firmware on this T-Deck. It speaks MeshCore, a " ..
        "long-range encrypted radio mesh -- your messages hop from " ..
        "device to device without needing the internet.\n\n" ..
        "The next few screens show how the keyboard works, then set " ..
        "the must-haves: your node name, where you are, your timezone, " ..
        "your colours and battery use. " ..
        "Nothing here is irreversible -- you can change every setting " ..
        "later from the Settings menu."

    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("Welcome", { right = M.progress_label(PATH) }),
        ui.scroll({ grow = 1 },
            ui.padding({ 12, 10, 10, 10 },
                ui.vbox({ gap = 6 }, {
                    ui.text_widget("Welcome to ezOS",
                        { color = "ACCENT", font = "ark12" }),
                    ui.text_widget(body,
                        { color = "TEXT", font = "ark12", wrap = true }),
                    -- A button (not just ENTER) so first run can be
                    -- started by touch alone (issue #524). It is the only
                    -- focusable node, so ENTER and the trackball click
                    -- activate it too.
                    ui.padding({ 6, 0, 0, 0 },
                        ui.button("Begin", {
                            on_press = function() M.advance(PATH) end,
                        })
                    ),
                })
            )
        ),
        ui.hint_bar({ { "enter", "begin" } }),
    })
end

function Welcome:handle_key(key)
    if key.special == "ENTER" then
        M.advance(PATH)
        return "handled"
    end
    -- BACKSPACE / ESCAPE intentionally swallowed: the user must commit
    -- the required steps before they can reach the desktop.
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then
        return "handled"
    end
    return nil
end

return Welcome
