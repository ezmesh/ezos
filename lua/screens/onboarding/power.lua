-- Onboarding step -- power profile.
--
-- Offers the bundles from services/power_profiles.lua. Balanced is
-- listed first so the initial focus lands on the default; pressing a
-- row applies that profile and advances. The choice can be changed
-- later in Settings -> Power.

local ui       = require("ezui")
local M        = require("screens.onboarding")
local profiles = require("services.power_profiles")

local PATH = "screens.onboarding.power"

-- Display order: the default first (it gets the initial focus), then
-- the saver, then performance.
local ORDER = { "balanced", "saver", "performance" }

local Power = { title = "Power", no_restore = true }

function Power:build(state)
    local rows = {
        ui.text_widget("How should the battery be used?",
            { color = "TEXT", font = "ark12", wrap = true }),
        ui.text_widget("Messages arrive in every profile. Change it later "
            .. "in Settings > Power.",
            { color = "TEXT_MUTED", font = "ark10", wrap = true }),
    }
    for _, id in ipairs(ORDER) do
        local p = profiles.BY_ID[id]
        -- Markers go in the title: a trailing label would overlap the
        -- subtitle, which spans the full row width.
        local title = p.name
        if id == profiles.DEFAULT then title = title .. " (recommended)" end
        rows[#rows + 1] = ui.list_item({
            title = title,
            subtitle = p.desc,
            on_press = function()
                profiles.apply(id)
                M.advance(PATH)
            end,
        })
    end
    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("Power", { back = true, right = M.progress_label(PATH) }),
        ui.scroll({ grow = 1 },
            ui.padding({ 10, 8, 10, 8 }, ui.vbox({ gap = 6 }, rows))),
        ui.hint_bar({ { "enter", "select" }, { "back", "back" } }),
    })
end

function Power:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then return "pop" end
    return nil
end

return Power
