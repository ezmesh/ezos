-- Radio settings: mesh advertisement controls.
--
-- An ADVERT is a flood-routed packet announcing this node's identity,
-- name, role, and optional location. Neighbouring nodes use them to
-- populate their contact list and build routing hints.
--
-- The firmware ships with auto-advert disabled so a freshly flashed
-- device is silent until the user decides how chatty it should be.
-- This screen exposes two axes:
--   * a toggle for periodic announce (off when interval is 0)
--   * a preset picker for the period (5 min / 30 min / 1 h / 6 h / 24 h)
--   * a "Send advert now" button for a one-shot announce
--
-- Both settings are persisted to NVS and re-applied by boot.lua on the
-- next cold start. See `PREF_ADV_INTERVAL` below for the pref key.

local ui = require("ezui")
local radio_params = require("services.radio_params")

local Radio = { title = "Radio" }

-- NVS is limited to 15-char keys, hence the abbreviated name. The value
-- is the announce interval in milliseconds; 0 means "auto-advert off".
-- The same key is read in lua/boot.lua to apply the interval at boot.
local PREF_ADV_INTERVAL = "adv_interval_ms"

-- Air-protocol profile. "meshcore" (default) or "meshtastic" -- the radio
-- can only listen to one at a time, so this is a hard re-tune of the
-- modulation params + sync word. Frequency stays put.
local PREF_RADIO_PROFILE = "radio_profile"

-- Queue TX spacing. Lower values send queued packets faster (more
-- responsive, more channel usage); higher values back off so neighbours
-- get a chance on the air. 50 ms is one step below the firmware default
-- of 100; the rest are conservative steps above. The same key is read in
-- lua/boot.lua and written by the onboarding step.
local PREF_TX_THROTTLE = "tx_throttle_ms"

local PROFILE_PRESETS = {
    { label = "MeshCore",   id = "meshcore"   },
    { label = "Meshtastic", id = "meshtastic" },
}

local function profile_index_for(id)
    for i, p in ipairs(PROFILE_PRESETS) do
        if p.id == id then return i end
    end
    return 1
end

-- Keep this list in sync with PRESETS in
-- lua/screens/onboarding/tx_throttle.lua so the two pickers tell the
-- same story. 200 ms is the firmware default. Values below 200 ms used
-- to be offered but were removed: a single packet at SF8/BW62.5 is ~1 s
-- on air, so anything tighter starves neighbours and causes the
-- receiver's FLOOD rebroadcast to clobber our follow-up TX. boot.lua
-- migrates old saved values up.
local TX_THROTTLE_PRESETS = {
    { label = "Default (200 ms)",   ms = 200 },
    { label = "Polite (400 ms)",    ms = 400 },
    { label = "Sparse (800 ms)",    ms = 800 },
}

local function tx_throttle_index_for(ms)
    if not ms or ms <= 0 then return 1 end  -- treat 0/missing as default
    local best_i, best_delta = 1, math.huge
    for i, p in ipairs(TX_THROTTLE_PRESETS) do
        local d = math.abs(p.ms - ms)
        if d < best_delta then best_i, best_delta = i, d end
    end
    return best_i
end

-- Index of the active radio preset in the dropdown. The list is every
-- entry of services/radio_presets.lua followed by "Custom"; Custom is
-- selected when the saved values match no preset.
local function preset_dropdown_index()
    local id = radio_params.current_preset()
    for i, p in ipairs(radio_params.PRESETS) do
        if p.id == id then return i end
    end
    return #radio_params.PRESETS + 1
end

-- Preset choices kept explicit so the UI label and stored ms value can't
-- drift. Order matches the dropdown display order (shortest first).
local INTERVAL_PRESETS = {
    { label = "5 minutes",  ms =      300000 },
    { label = "30 minutes", ms =     1800000 },
    { label = "1 hour",     ms =     3600000 },
    { label = "6 hours",    ms =    21600000 },
    { label = "24 hours",   ms =    86400000 },
}

-- Map a stored ms value to the closest preset index. Used when rebuilding
-- state from the pref — if a past firmware wrote a custom value that no
-- longer matches any preset, we still pick the nearest one so the UI
-- shows something sensible.
local function preset_index_for(ms)
    if not ms or ms <= 0 then return 1 end
    local best_i, best_delta = 1, math.huge
    for i, p in ipairs(INTERVAL_PRESETS) do
        local d = math.abs(p.ms - ms)
        if d < best_delta then best_i, best_delta = i, d end
    end
    return best_i
end

-- Format the current announce interval for the status line.
local function interval_label(ms)
    if not ms or ms == 0 then return "Off" end
    for _, p in ipairs(INTERVAL_PRESETS) do
        if p.ms == ms then return "Every " .. p.label end
    end
    -- Custom value written by a future screen — just show minutes.
    return string.format("Every %.0f min", ms / 60000)
end

function Radio.initial_state()
    local saved = tonumber(ez.storage.get_pref(PREF_ADV_INTERVAL, 0)) or 0
    -- Stored as string -- ez.storage.set_pref(float) routes through
    -- putFloat which lands as a NVS blob the read-back path can't
    -- decode, so the wizard stringifies and we follow suit.
    local saved_profile = ez.storage.get_pref(PREF_RADIO_PROFILE, "meshcore")
    local saved_tx = tonumber(ez.storage.get_pref(PREF_TX_THROTTLE, 0)) or 0
    return {
        enabled     = saved > 0,
        -- If the toggle is off but the user previously picked a preset,
        -- we remember the choice so flipping the toggle back on restores
        -- the same interval rather than forcing a re-pick.
        preset_idx   = preset_index_for(saved),
        radio_idx    = preset_dropdown_index(),
        profile_idx  = profile_index_for(saved_profile),
        tx_idx       = tx_throttle_index_for(saved_tx),
        last_action  = nil,  -- "Sent" / "Saved" transient feedback
    }
end

local function apply_interval(state)
    local ms = state.enabled and INTERVAL_PRESETS[state.preset_idx].ms or 0
    ez.storage.set_pref(PREF_ADV_INTERVAL, ms)
    -- Let the power service scale it for the current battery tier.
    local ok, power = pcall(require, "services.power")
    if ok and power.apply_announce then power.apply_announce()
    else ez.mesh.set_announce_interval(ms) end
end

function Radio:build(state)
    local content = {}

    -- Section: Preset picker. A preset writes frequency, BW, SF, CR and
    -- (where the source defines them) path hash size and region, applies
    -- them to the radio immediately and persists them for the next boot.
    -- "Custom" is only a display state: it is shown when the saved values
    -- match no preset, and choosing it changes nothing.
    content[#content + 1] = ui.padding({ 8, 8, 4, 8 },
        ui.text_widget("Preset", { color = "ACCENT", font = "ark12" })
    )

    do
        local labels = {}
        for _, p in ipairs(radio_params.PRESETS) do
            labels[#labels + 1] = p.label
        end
        labels[#labels + 1] = "Custom"
        state.radio_idx = preset_dropdown_index()
        content[#content + 1] = ui.padding({ 2, 6, 2, 6 },
            ui.dropdown(labels, {
                value = state.radio_idx,
                on_change = function(idx)
                    local preset = radio_params.PRESETS[idx]
                    if not preset then return end
                    if radio_params.apply_preset(preset.id) then
                        state.last_action = "Preset: " .. preset.label
                    end
                    self:set_state({})
                end,
            })
        )
    end

    content[#content + 1] = ui.padding({ 2, 8, 8, 8 },
        ui.text_widget(
            "Suggested settings from the official MeshCore tool. All " ..
            "nodes in your mesh must use the same frequency, bandwidth, " ..
            "SF and CR. Picking one re-tunes the radio immediately and " ..
            "persists across reboots; check which one your local " ..
            "community uses.",
            { wrap = true, color = "TEXT_MUTED", font = "ark10" }
        )
    )

    -- Section: MeshCore parameters. Persisted by services/radio_params
    -- (radio_bw, radio_sf, radio_cr, path_hash, region) and re-applied
    -- at boot. Every node in a mesh must share BW / SF / CR.
    local rp = radio_params.get()
    content[#content + 1] = ui.padding({ 8, 8, 4, 8 },
        ui.text_widget("MeshCore settings", { color = "ACCENT", font = "ark12" })
    )
    local function picker(label, values, fmt, field, current)
        local labels, idx = {}, 1
        for i, v in ipairs(values) do
            labels[i] = fmt(v)
            if v == current then idx = i end
        end
        content[#content + 1] = ui.section_label(label)
        content[#content + 1] = ui.padding({ 2, 6, 2, 6 },
            ui.dropdown(labels, {
                value = idx,
                on_change = function(i)
                    if radio_params.set(field, values[i]) then
                        state.last_action = label .. ": " .. labels[i]
                    end
                    self:set_state({})
                end,
            }))
    end
    picker("Bandwidth", radio_params.BANDWIDTHS,
        function(v) return tostring(v) .. " kHz" end, "bw", rp.bw)
    picker("Spreading factor", { 7, 8, 9, 10, 11, 12 },
        function(v) return "SF" .. v end, "sf", rp.sf)
    picker("Coding rate", { 5, 6, 7, 8 },
        function(v) return "4/" .. v end, "cr", rp.cr)
    picker("Path hash", { 1, 2, 3 },
        function(v) return v .. (v == 1 and " byte" or " bytes") end, "path_hash", rp.path_hash)

    content[#content + 1] = ui.list_item({
        title = "Region",
        subtitle = rp.region ~= "" and rp.region or "None (unscoped)",
        on_press = function()
            require("ezui.dialog").prompt({
                title = "Region",
                message = "Default flood scope, e.g. nl. Empty = unscoped.",
                value = rp.region,
            }, function(v)
                v = (v or ""):gsub("^%s+", ""):gsub("%s+$", "")
                if radio_params.set("region", v) then
                    state.last_action = "Region: " .. (v ~= "" and v or "none")
                else
                    state.last_action = "Invalid region name"
                end
                self:set_state({})
            end)
        end,
    })
    content[#content + 1] = ui.padding({ 2, 8, 8, 8 },
        ui.text_widget(
            "Path hash: bytes per hop in paths this node starts. " ..
            "Region: floods are tagged with this scope; repeaters only " ..
            "forward regions they carry. Channels can override it.",
            { wrap = true, color = "TEXT_MUTED", font = "ark10" }
        )
    )

    -- Section: Air protocol. The SX1262 is single-tuner, so this is a
    -- hard switch -- while Meshtastic is selected the device cannot see
    -- MeshCore traffic and vice versa. Frequency is preserved.
    content[#content + 1] = ui.padding({ 8, 8, 4, 8 },
        ui.text_widget("Protocol", { color = "ACCENT", font = "ark12" })
    )

    do
        local profile_labels = {}
        for _, p in ipairs(PROFILE_PRESETS) do
            profile_labels[#profile_labels + 1] = p.label
        end
        content[#content + 1] = ui.padding({ 2, 6, 2, 6 },
            ui.dropdown(profile_labels, {
                value = state.profile_idx,
                on_change = function(idx)
                    local preset = PROFILE_PRESETS[idx]
                    if not preset then return end
                    -- radio_params keeps the pref only when the radio
                    -- accepted the switch, and retunes frequency and
                    -- modulation for the chosen protocol.
                    if radio_params.set_profile(preset.id) then
                        state.profile_idx = idx
                        state.last_action = "Protocol: " .. preset.label
                    else
                        state.last_action = "Could not switch to " .. preset.label
                    end
                    self:set_state({})
                end,
            })
        )
    end

    content[#content + 1] = ui.padding({ 2, 8, 8, 8 },
        ui.text_widget(
            "MeshCore is the native ezOS protocol. Meshtastic moves " ..
            "the radio to a Meshtastic mesh (Tools > Meshtastic shows " ..
            "its messages and nodes). MeshCore messages are neither " ..
            "received nor sent until you switch back.",
            { wrap = true, color = "TEXT_MUTED", font = "ark10" }
        )
    )

    -- Section: TX queue spacing. Persisted under tx_throttle_ms; the
    -- onboarding wizard uses the same key so a value picked there shows
    -- up here on first boot.
    content[#content + 1] = ui.padding({ 8, 8, 4, 8 },
        ui.text_widget("TX queue spacing", { color = "ACCENT", font = "ark12" })
    )

    do
        local tx_labels = {}
        for _, p in ipairs(TX_THROTTLE_PRESETS) do
            tx_labels[#tx_labels + 1] = p.label
        end
        content[#content + 1] = ui.padding({ 2, 6, 2, 6 },
            ui.dropdown(tx_labels, {
                value = state.tx_idx,
                on_change = function(idx)
                    local preset = TX_THROTTLE_PRESETS[idx]
                    if not preset then return end
                    state.tx_idx = idx
                    if ez.mesh and ez.mesh.set_tx_throttle then
                        ez.mesh.set_tx_throttle(preset.ms)
                    end
                    ez.storage.set_pref(PREF_TX_THROTTLE, preset.ms)
                    state.last_action = "TX spacing: " .. preset.label
                    self:set_state({})
                end,
            })
        )
    end

    content[#content + 1] = ui.padding({ 2, 8, 8, 8 },
        ui.text_widget(
            "Minimum gap between queued transmissions. Faster = more " ..
            "responsive but heavier on the channel; politer settings " ..
            "leave more air-time for neighbours.",
            { wrap = true, color = "TEXT_MUTED", font = "ark10" }
        )
    )

    -- Section: Auto-advert toggle + interval picker
    content[#content + 1] = ui.padding({ 8, 8, 4, 8 },
        ui.text_widget("Auto-advert", { color = "ACCENT", font = "ark12" })
    )

    content[#content + 1] = ui.padding({ 2, 6, 2, 6 },
        ui.toggle("Enabled", state.enabled, {
            on_change = function(val)
                state.enabled = val
                apply_interval(state)
                state.last_action = val and "Auto-advert on" or "Auto-advert off"
                self:set_state({})
            end,
        })
    )

    -- Interval presets. The dropdown is only meaningful when the toggle
    -- is on; we still let the user pick while off so the choice sticks
    -- for when they re-enable it.
    local options = {}
    for _, p in ipairs(INTERVAL_PRESETS) do
        options[#options + 1] = p.label
    end
    content[#content + 1] = ui.padding({ 2, 6, 2, 6 },
        ui.dropdown(options, {
            value = state.preset_idx,
            on_change = function(idx)
                state.preset_idx = idx
                apply_interval(state)
                state.last_action = "Interval set to " .. INTERVAL_PRESETS[idx].label
                self:set_state({})
            end,
        })
    )

    content[#content + 1] = ui.padding({ 2, 8, 6, 8 },
        ui.text_widget(
            "Current: " .. interval_label(state.enabled
                and INTERVAL_PRESETS[state.preset_idx].ms or 0),
            { color = "TEXT_MUTED", font = "ark10" }
        )
    )

    -- On-air timestamp source for adverts, DMs, channel messages and REQ
    -- tags. Pref mesh_time, applied at boot by lua/boot.lua. Both modes
    -- rise strictly across reboots; see src/mesh/wire_clock.h.
    do
        local mode = ez.storage.get_pref("mesh_time", "clock")
        content[#content + 1] = ui.padding({ 2, 6, 2, 6 },
            ui.dropdown({ "Mesh time: Clock", "Mesh time: Counter only" }, {
                value = mode == "counter" and 2 or 1,
                on_change = function(idx)
                    local m = idx == 2 and "counter" or "clock"
                    ez.storage.set_pref("mesh_time", m)
                    if ez.mesh.set_time_mode then
                        ez.mesh.set_time_mode(m)
                    end
                    state.last_action = idx == 2 and "Mesh time: counter only"
                        or "Mesh time: clock"
                    self:set_state({})
                end,
            })
        )
        content[#content + 1] = ui.padding({ 2, 8, 6, 8 },
            ui.text_widget(
                "Timestamp on adverts and messages. Clock uses the real " ..
                "time once it is set (GPS, Wi-Fi). Counter only ignores " ..
                "the clock; pick it if this device's time is often wrong.",
                { wrap = true, color = "TEXT_MUTED", font = "ark10" }
            )
        )
    end

    content[#content + 1] = ui.list_item({
        title = "Relay spam filter...",
        subtitle = "Block/allow lists and rate limits while repeating",
        on_press = function() require("screens.settings.spam_settings").open() end,
    })

    -- Section: one-shot
    content[#content + 1] = ui.padding({ 12, 8, 4, 8 },
        ui.text_widget("Manual", { color = "ACCENT", font = "ark12" })
    )

    content[#content + 1] = ui.list_item({
        title = "Send advert now",
        subtitle = "One-shot flood announce",
        on_press = function()
            local ok = ez.mesh.send_announce()
            state.last_action = ok and "Advert sent"
                or "Advert failed (radio not ready?)"
            self:set_state({})
        end,
    })

    if state.last_action then
        content[#content + 1] = ui.padding({ 8, 8, 8, 8 },
            ui.text_widget(state.last_action, {
                color = "TEXT_SEC", font = "ark10",
            })
        )
    end

    -- Section: explanation
    content[#content + 1] = ui.padding({ 12, 8, 8, 8 },
        ui.text_widget(
            "Adverts announce this node to the mesh. Disabled by default " ..
            "to keep a fresh device silent; enable to let neighbours " ..
            "discover you automatically.",
            { color = "TEXT_MUTED", font = "ark10", wrap = true }
        )
    )

    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("Radio", { back = true }),
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, content)),
        ui.hint_bar({ { "enter", "select" }, { "back", "back" } }),
    })
end

function Radio:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then
        return "pop"
    end
    return nil
end

return Radio
