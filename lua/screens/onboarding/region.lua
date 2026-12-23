-- Onboarding step 3 of 5 — radio region / frequency.
--
-- LoRa is regulated per region. Picking the wrong band is illegal in
-- most countries and won't reach any neighbours anyway. The wizard
-- offers the MeshCore presets from services/radio_presets.lua; advanced
-- users can fine-tune later in Settings -> Radio.
--
-- radio_params.apply_preset() persists the full preset (frequency, BW,
-- SF, CR, and path hash / region where defined) and applies it to the
-- radio immediately; lua/boot.lua re-applies it at boot.

local ui = require("ezui")
local M  = require("screens.onboarding")

local PATH = "screens.onboarding.region"

local radio_params = require("services.radio_params")
local PRESETS = radio_params.PRESETS

local LABELS = {}
for i, p in ipairs(PRESETS) do
    LABELS[i] = p.label .. " (" .. p.freq .. " MHz)"
end

-- Start on the preset the saved values already match, else the first
-- entry (Netherlands, the firmware default).
local function default_index()
    local id = radio_params.current_preset()
    for i, p in ipairs(PRESETS) do
        if p.id == id then return i end
    end
    return 1
end

local Region = { title = "Region", no_restore = true }

function Region.initial_state()
    return { idx = default_index() }
end

function Region:_commit(idx)
    local preset = PRESETS[idx]
    if not preset then return end
    radio_params.apply_preset(preset.id)
    M.advance(PATH)
end

function Region:build(state)
    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("Region", { back = true, right = M.progress_label(PATH) }),
        ui.scroll({ grow = 1 },
            ui.padding({ 10, 12, 10, 12 },
                ui.vbox({ gap = 6 }, {
                    ui.text_widget("Which radio preset does your community use?",
                        { color = "TEXT", font = "ark12", wrap = true }),
                    ui.text_widget(
                        "Pick the settings for your country or region. All " ..
                        "nodes in your mesh must use the same ones.",
                        { color = "TEXT_MUTED", font = "ark10", wrap = true }),
                    ui.padding({ 6, 0, 0, 0 },
                        ui.dropdown(LABELS, {
                            value = state.idx,
                            on_change = function(idx) state.idx = idx end,
                        })
                    ),
                    ui.padding({ 12, 0, 0, 0 },
                        ui.button("Continue", {
                            on_press = function() self:_commit(state.idx) end,
                        })
                    ),
                })
            )
        ),
        ui.hint_bar({ { "enter", "next" }, { "back", "back" } }),
    })
end

function Region:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then return "pop" end
    return nil
end

return Region
