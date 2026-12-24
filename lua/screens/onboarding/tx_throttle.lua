-- Onboarding step -- TX queue spacing.
--
-- Sets the minimum interval between queued packet transmissions. The
-- 200 ms default matches the firmware default; the higher options are
-- more polite to neighbours in a busy mesh. Stored under
-- `tx_throttle_ms` and re-applied at boot by lua/boot.lua. Mirrors the
-- picker on Settings -> Radio.

local ui = require("ezui")
local M  = require("screens.onboarding")

local PATH = "screens.onboarding.tx_throttle"
local PREF = "tx_throttle_ms"

-- Keep this in sync with TX_THROTTLE_PRESETS in
-- lua/screens/settings/radio_settings.lua. Values below 200 ms used to
-- be exposed but were removed: at SF8/BW62.5 a single packet is ~1 s on
-- air, so anything tighter starves neighbours and causes the receiver's
-- FLOOD rebroadcast to collide with our follow-up TX. boot.lua migrates
-- old saved values up.
local PRESETS = {
    { label = "Default (200 ms)", ms = 200 },
    { label = "Polite (400 ms)",  ms = 400 },
    { label = "Sparse (800 ms)",  ms = 800 },
}

local LABELS = {}
for i, p in ipairs(PRESETS) do LABELS[i] = p.label end

local function default_index()
    local saved = tonumber(ez.storage.get_pref(PREF, 0)) or 0
    if saved <= 0 then return 1 end  -- "Default" is index 1
    local best_i, best_delta = 1, math.huge
    for i, p in ipairs(PRESETS) do
        local d = math.abs(p.ms - saved)
        if d < best_delta then best_i, best_delta = i, d end
    end
    return best_i
end

local TxThrottle = { title = "TX spacing", no_restore = true }

function TxThrottle.initial_state()
    return { idx = default_index() }
end

function TxThrottle:_commit(idx)
    local preset = PRESETS[idx]
    if not preset then return end
    if ez.mesh and ez.mesh.set_tx_throttle then
        ez.mesh.set_tx_throttle(preset.ms)
    end
    ez.storage.set_pref(PREF, preset.ms)
    M.advance(PATH)
end

function TxThrottle:build(state)
    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("TX spacing", { back = true, right = M.progress_label(PATH) }),
        ui.scroll({ grow = 1 },
            ui.padding({ 10, 12, 10, 12 },
                ui.vbox({ gap = 6 }, {
                    ui.text_widget("How fast should the radio drain its send queue?",
                        { color = "TEXT", font = "ark12", wrap = true }),
                    ui.text_widget(
                        "This is the minimum gap between queued " ..
                        "transmissions. Faster = more responsive but " ..
                        "heavier on the channel. You can change this " ..
                        "later under Settings > Radio.",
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

function TxThrottle:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then return "pop" end
    return nil
end

return TxThrottle
