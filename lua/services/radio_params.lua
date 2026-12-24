-- radio_params: persisted LoRa modulation, path hash size and flood scope.
--
-- One place that reads the radio prefs and pushes them into the radio
-- driver and the mesh stack. boot.lua calls apply() once after radio
-- init; Settings > Radio calls the setters, which persist and apply.
--
-- Prefs (all strings, NVS keys <= 15 chars):
--   radio_freq_mhz  carrier in MHz          default 869.618
--   radio_bw        bandwidth in kHz        default 62.5
--   radio_sf        spreading factor 5..12  default 7
--   radio_cr        coding rate 5..8 (4/x)  default 5
--   path_hash       bytes per hop 1..3      default 2 (originated packets)
--   region          default flood scope     default "nl"; "*" = unscoped
--
--   radio_preset    id of the last preset applied (disambiguates presets
--                   that share values, e.g. Hungary / Slovakia / NL)
--
-- The defaults are the Dutch MeshCore community settings. The full preset
-- list (with sources) is in services/radio_presets.lua; apply_preset(id)
-- writes one at once.

local M = {}

M.DEFAULTS = {
    freq = 869.618, bw = 62.5, sf = 7, cr = 5, path_hash = 2, region = "nl",
}
M.PRESETS = require("services.radio_presets")
for _, p in ipairs(M.PRESETS) do
    if p.id == "nl" then M.NL_PRESET = p end
end

M.BANDWIDTHS = { 7.8, 10.4, 15.6, 20.8, 31.25, 41.7, 62.5, 125, 250, 500 }
M.UNSCOPED = "*"

local function num(key, default)
    local v = tonumber(ez.storage.get_pref(key, ""))
    if v == nil or v <= 0 then return default end
    return v
end

--- Current saved values (defaults filled in).
--- @function get()
--- @return table { freq, bw, sf, cr, path_hash, region } where region "" means unscoped
function M.get()
    local region = ez.storage.get_pref("region", "")
    if region == nil or region == "" then region = M.DEFAULTS.region end
    if region == M.UNSCOPED then region = "" end
    return {
        freq = num("radio_freq_mhz", M.DEFAULTS.freq),
        bw = num("radio_bw", M.DEFAULTS.bw),
        sf = math.floor(num("radio_sf", M.DEFAULTS.sf)),
        cr = math.floor(num("radio_cr", M.DEFAULTS.cr)),
        path_hash = math.floor(num("path_hash", M.DEFAULTS.path_hash)),
        region = region,
    }
end

-- The profile the radio is actually on. The pref can disagree after a
-- failed switch, and the modulation prefs must follow the radio.
local function meshcore_profile()
    if ez.radio and ez.radio.get_profile then return ez.radio.get_profile() == "meshcore" end
    return ez.storage.get_pref("radio_profile", "meshcore") == "meshcore"
end

--- Push the modulation prefs (BW / SF / CR) into the radio. Skipped while
--- a non-MeshCore radio profile is active, since that profile owns them.
--- @function apply_modulation()
function M.apply_modulation()
    if not (ez.radio and meshcore_profile()) then return end
    local v = M.get()
    if ez.radio.set_bandwidth then ez.radio.set_bandwidth(v.bw) end
    if ez.radio.set_spreading_factor then ez.radio.set_spreading_factor(v.sf) end
    if ez.radio.set_coding_rate then ez.radio.set_coding_rate(v.cr) end
end

--- Put the radio on the profile named by the `radio_profile` pref.
--- MeshCore: saved frequency and modulation. Meshtastic: the frequency
--- slot and modulation of the saved Meshtastic region, preset and primary
--- channel (services.meshtastic.radio_settings()). On any failure the
--- radio is put back on MeshCore.
--- @function apply_profile()
--- @return boolean true when the radio ended up on the requested profile
function M.apply_profile()
    if not (ez.radio and ez.radio.set_profile) then return false end
    local v = M.get()
    local want = ez.storage.get_pref("radio_profile", "meshcore")
    if want == "meshtastic" then
        local ok, mt = pcall(require, "services.meshtastic")
        local f = ok and mt.radio_settings() or nil
        if f and ez.radio.set_frequency(f.mhz) == "ok"
            and ez.radio.set_profile("meshtastic") == "ok"
            and ez.radio.set_bandwidth(f.bw) == "ok"
            and ez.radio.set_spreading_factor(f.sf) == "ok"
            and ez.radio.set_coding_rate(f.cr) == "ok" then
            return true
        end
    end
    ez.radio.set_frequency(v.freq)
    local back = ez.radio.set_profile("meshcore") == "ok"
    M.apply_modulation()
    return back and want ~= "meshtastic"
end

--- Switch the air protocol and remember it. The pref is only kept when
--- the radio accepted the switch; otherwise the previous profile is
--- restored.
--- @function set_profile(id)
--- @param id "meshcore" | "meshtastic"
--- @return boolean
function M.set_profile(id)
    if id ~= "meshcore" and id ~= "meshtastic" then return false end
    local previous = ez.storage.get_pref("radio_profile", "meshcore")
    ez.storage.set_pref("radio_profile", id)
    if M.apply_profile() then return true end
    ez.storage.set_pref("radio_profile", previous)
    M.apply_profile()
    return false
end

--- Apply every saved radio pref: frequency, protocol profile, modulation,
--- path hash size and default flood scope.
--- @function apply()
function M.apply()
    local v = M.get()
    if ez.radio and ez.radio.set_frequency then ez.radio.set_frequency(v.freq) end
    M.apply_profile()
    if ez.mesh and ez.mesh.set_path_hash_size then ez.mesh.set_path_hash_size(v.path_hash) end
    if ez.mesh and ez.mesh.set_default_scope then
        if not ez.mesh.set_default_scope(v.region) then ez.mesh.set_default_scope("") end
    end
end

--- Persist and apply one setting. Returns false for an invalid value.
--- @function set(field, value)
--- @param field "freq" | "bw" | "sf" | "cr" | "path_hash" | "region"
--- @param value number, or region name string ("" = unscoped)
--- @return boolean
function M.set(field, value)
    if field == "region" then
        value = tostring(value or "")
        if value ~= "" and not (ez.mesh.region_valid and ez.mesh.region_valid(value)) then
            return false
        end
        value = value:gsub("^#", "")
        ez.storage.set_pref("region", value == "" and M.UNSCOPED or value)
        if ez.mesh.set_default_scope then ez.mesh.set_default_scope(value) end
        return true
    end
    value = tonumber(value)
    if not value then return false end
    if field == "freq" then
        if value < 137 or value > 1020 then return false end
        ez.storage.set_pref("radio_freq_mhz", tostring(value))
        -- The Meshtastic profile owns the frequency while it is active.
        if ez.radio.set_frequency and meshcore_profile() then ez.radio.set_frequency(value) end
    elseif field == "bw" then
        local ok = false
        for _, b in ipairs(M.BANDWIDTHS) do if b == value then ok = true end end
        if not ok then return false end
        ez.storage.set_pref("radio_bw", tostring(value))
        M.apply_modulation()
    elseif field == "sf" then
        if value < 5 or value > 12 or value % 1 ~= 0 then return false end
        ez.storage.set_pref("radio_sf", tostring(value))
        M.apply_modulation()
    elseif field == "cr" then
        if value < 5 or value > 8 or value % 1 ~= 0 then return false end
        ez.storage.set_pref("radio_cr", tostring(value))
        M.apply_modulation()
    elseif field == "path_hash" then
        if value < 1 or value > 3 or value % 1 ~= 0 then return false end
        ez.storage.set_pref("path_hash", tostring(value))
        if ez.mesh.set_path_hash_size then ez.mesh.set_path_hash_size(value) end
    else
        return false
    end
    return true
end

local function find_preset(id)
    for _, p in ipairs(M.PRESETS) do
        if p.id == id then return p end
    end
    return nil
end

local function matches(v, p)
    if math.abs(v.freq - p.freq) >= 0.001 or v.bw ~= p.bw or v.sf ~= p.sf
        or v.cr ~= p.cr then
        return false
    end
    -- Fields a preset does not define are not part of the comparison.
    if p.path_hash ~= nil and v.path_hash ~= p.path_hash then return false end
    if p.region ~= nil and v.region ~= p.region then return false end
    return true
end

--- Id of the first preset whose values equal `values` (as returned by
--- get(); defaults to the saved values), or nil when none matches
--- ("Custom").
--- @function preset_for(values)
--- @return string|nil
function M.preset_for(values)
    local v = values or M.get()
    for _, p in ipairs(M.PRESETS) do
        if matches(v, p) then return p.id end
    end
    return nil
end

--- The active preset id: the last applied one while the saved values
--- still match it, otherwise preset_for(), otherwise nil (Custom).
--- @function current_preset()
--- @return string|nil
function M.current_preset()
    local v = M.get()
    local last = find_preset(ez.storage.get_pref("radio_preset", ""))
    if last and matches(v, last) then return last.id end
    return M.preset_for(v)
end

--- Write and apply one preset by id. Fields the preset does not define
--- (path hash, region) keep their saved value. Returns false for an
--- unknown id.
--- @function apply_preset(id)
--- @return boolean
function M.apply_preset(id)
    local p = find_preset(id)
    if not p then return false end
    ez.storage.set_pref("radio_freq_mhz", tostring(p.freq))
    ez.storage.set_pref("radio_bw", tostring(p.bw))
    ez.storage.set_pref("radio_sf", tostring(p.sf))
    ez.storage.set_pref("radio_cr", tostring(p.cr))
    if p.path_hash then ez.storage.set_pref("path_hash", tostring(p.path_hash)) end
    if p.region then ez.storage.set_pref("region", p.region) end
    ez.storage.set_pref("radio_preset", p.id)
    M.apply()
    return true
end

--- Write and apply the Dutch MeshCore community settings: 869.618 MHz,
--- BW 62.5 kHz, SF7, CR 4/5, 2-byte path hashes, region "nl".
--- @function apply_nl_preset()
function M.apply_nl_preset()
    M.apply_preset("nl")
end

--- True when the saved values equal the NL preset.
--- @function is_nl()
function M.is_nl()
    return matches(M.get(), M.NL_PRESET)
end

return M
