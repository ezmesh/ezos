-- prefs_registry: authoritative list of every ez.storage pref the
-- firmware itself sets or reads.
--
-- The registry exists for three reasons:
--   1. Documentation: one place to read to know what a pref means and
--      what values are valid.
--   2. Defaults: `reset(key)` knows the canonical default to write back.
--   3. System vs user: the dev prefs editor contrasts registered keys
--      with the full NVS keyset so ad-hoc user prefs stand out.
--
-- Each entry:
--   key         — NVS key (must be <=15 chars)
--   type        — "int8" | "uint8" | "int16" | "uint16" | "int32" |
--                 "uint32" | "int64" | "uint64" | "string" | "blob"
--                 Matches the type label returned by ez.storage.list_prefs.
--                 For bool-ish toggles use "int8" with min=0,max=1.
--   default     — canonical default value (used by reset()).
--   description — human-readable one-liner for the editor.
--   options     — optional array of string values (for enum-ish prefs).
--                 When set the editor offers a picker instead of free text.
--   min, max    — optional numeric bounds for integer prefs.
--   secret      — optional; true for values that must not be shown in
--                 plain text (passwords, keys, hashes). The dev prefs
--                 editor masks them; see registry.is_secret().

local registry = {}

local ENTRIES = {
    -- ---- Radio (services/radio_params.lua; defaults = MeshCore NL) ----
    { key = "radio_freq_mhz", type = "string", default = "869.618",
      description = "LoRa carrier frequency (MHz)" },
    { key = "radio_bw", type = "string", default = "62.5",
      options = { "7.8", "10.4", "15.6", "20.8", "31.25", "41.7", "62.5", "125", "250", "500" },
      description = "LoRa bandwidth (kHz)" },
    { key = "radio_sf", type = "string", default = "7",
      options = { "5", "6", "7", "8", "9", "10", "11", "12" },
      description = "LoRa spreading factor" },
    { key = "radio_cr", type = "string", default = "5", options = { "5", "6", "7", "8" },
      description = "LoRa coding rate (4/x)" },
    { key = "radio_profile", type = "string", default = "meshcore",
      options = { "meshcore", "meshtastic" },
      description = "Air protocol the radio is tuned to (use Tools > Meshtastic to switch)" },
    { key = "mt_region", type = "string", default = "EU_868",
      description = "Meshtastic region (frequency band)" },
    { key = "mt_preset", type = "string", default = "LongFast",
      description = "Meshtastic modem preset" },
    { key = "mt_channels", type = "string", default = "",
      secret = true,
      description = "Meshtastic channels: name|base64 key;... (first = primary)" },
    { key = "path_hash", type = "string", default = "2", options = { "1", "2", "3" },
      description = "Path hash bytes per hop for packets we originate" },
    { key = "move_mode", type = "string", default = "auto", options = { "auto", "on", "off" },
      description = "Moving mode: skip stale DM routes while travelling (auto = GPS)" },
    { key = "mesh_time", type = "string", default = "clock", options = { "clock", "counter" },
      description = "On-air timestamps: wall clock when set, or counter only" },
    { key = "radio_preset", type = "string", default = "",
      description = "Id of the last radio preset applied (services/radio_presets.lua)" },
    { key = "region", type = "string", default = "nl",
      description = "Default flood scope (MeshCore region); * = unscoped" },
    { key = "repeat_mode", type = "string", default = "off", options = { "off", "charging", "always" }, description = "Mesh repeater power gate" },
    { key = "live_in", type = "string", default = "0", options = { "0", "1" },
      description = "Accept live location pins from contacts and private channels" },
    { key = "reader_pos", type = "string", default = "[]",
      description = "Reader positions for eight recent files (JSON)" },
    { key = "reader_size", type = "string", default = "normal",
      options = { "normal", "large", "xlarge" },
      description = "Reader body text size" },
    { key="sos_contacts", type="string", default="", description="Up to four SOS contact public keys" },
    { key="sos_interval", type="string", default="5", description="SOS repeat interval, 1-60 minutes" },
    { key="sos_message", type="string", default="Please help", description="SOS message, up to 40 ASCII characters" },
    { key="sos_state", type="string", default="", description="Active SOS session start and elapsed time; cleared on stop" },
    { key = "clock_alarms", type = "string", default = "1",
      description = "Daily alarms: v1;minute,enabled,last_date records" },
    { key = "clock_dnd", type = "string", default = "0", options = { "0", "1" },
      description = "Silence clock alerts during Do Not Disturb" },
    { key = "pwr_off_pct", type = "string", default = "0", options = { "0", "2", "3", "5" },
      description = "Auto power off battery level in percent (0 = off)" },
    -- ---- Messages ---------------------------------------------------
    { key = "late_ack_days", type = "string", default = "7",
      options = { "1", "3", "7", "30" },
      description = "Days an unconfirmed DM still accepts a late ACK" },
    -- Per-channel ch_p_<name> keys (services/channels pref_key) opt a
    -- channel into encrypted saved history; only #Public has a fixed key.
    { key = "ch_p__Public", type = "string", default = "0", options = { "0", "1" },
      description = "Save #Public history encrypted across reboots" },
    -- ---- Display ----------------------------------------------------
    { key = "screen_bright", type = "int32", default = 200, min = 10, max = 255,
      description = "LCD backlight brightness (10-255)" },
    { key = "kb_backlight",       type = "int32", default = 0,   min = 0,  max = 255,
      description = "Keyboard backlight brightness (0-255)" },
    { key = "kb_bl_secs",         type = "int32", default = 10,  min = 0,  max = 600,
      description = "Keyboard backlight off after this many seconds without input (0 stays lit)" },
    { key = "accent_color",       type = "int32", default = 0,
      description = "Accent colour (RGB565; 0 uses the first preset)" },
    { key = "ss_timeout",         type = "int32", default = 0, min = 0, max = 1800,
      description = "Seconds of idle before the screensaver fires (0 disables)" },
    { key = "ss_autodim",         type = "string", default = "1",
      options = { "0", "1" },
      description = "Pre-dim the display ~30s before the screensaver fires" },
    { key = "ss_bright",          type = "int32", default = 30, min = 10, max = 100,
      description = "Screensaver / pre-dim brightness, percent of normal" },
    { key = "disp_spi_mhz",       type = "int32", default = 80, min = 40, max = 80,
      description = "LCD SPI write clock in MHz (40/60/80; 60 runs at 40). Reboot to apply" },
    { key = "disp_dirty",         type = "string", default = "0",
      options = { "0", "1" },
      description = "Push only changed screen regions on flush. Reboot to apply" },
    { key = "disp_dma",           type = "string", default = "0",
      options = { "0", "1" },
      description = "Flush via DMA bounce buffers (uses ~8 KB DMA RAM). Reboot to apply" },
    { key = "disp_off_delay",     type = "int32", default = 5, min = 0, max = 60,
      description = "Minutes after screensaver before backlight turns off (0 = never)" },

    -- ---- Wallpaper --------------------------------------------------
    { key = "wallpaper",      type = "string", default = "synthwave",
      description = "Current built-in wallpaper name" },
    { key = "wallpaper_path", type = "string", default = "",
      description = "Custom wallpaper file path (overrides 'wallpaper' when set)" },
    { key = "wp_rotate",      type = "string", default = "boot",
      options = { "off", "boot", "shown" },
      description = "Auto-rotate trigger: off, once per boot, or every time shown" },
    { key = "text_size",      type = "string", default = "normal",
      options = { "normal", "large", "xlarge" },
      description = "Text size: normal, large or xlarge (bigger bitmap fonts and rows)" },
    { key = "wall_anim",      type = "string", default = "1",
      options = { "0", "1" },
      description = "Animated contour wallpaper on the new-style Desktop" },
    { key = "wall_style",     type = "string", default = "lines",
      options = { "lines", "terraces", "ripple", "dither" },
      description = "Animated wallpaper style: lines, terraces, ripple or dither" },
    { key = "ui_restore",     type = "string", default = "1",
      options = { "0", "1" },
      description = "Reopen the screen stack after a crash; offer it after a power cut" },
    { key = "dev_mode",       type = "string", default = "0",
      options = { "0", "1" },
      description = "Developer mode: show the Diagnostics and Dev menu tabs" },
    { key = "boot_anim",      type = "string", default = "1",
      options = { "0", "1" },
      description = "Animated contour boot splash (read by C++ before Lua)" },

    -- ---- Keyboard ---------------------------------------------------
    { key = "kb_rep_enable", type = "string", default = "1",
      options = { "0", "1" },
      description = "Key repeat enabled ('1' / '0'; legacy string flag)" },
    { key = "kb_rep_delay",  type = "int32", default = 400, min = 50, max = 1500,
      description = "Initial delay before key repeat (ms)" },
    { key = "kb_rep_rate",   type = "int32", default = 50, min = 20, max = 500,
      description = "Interval between repeated key events (ms)" },
    { key = "kb_tb_intr",    type = "string", default = "1",
      options = { "0", "1" },
      description = "Trackball interrupt mode enabled ('1' / '0')" },

    -- ---- Accessibility / input fallbacks (services.accessibility) ---
    { key = "touch_off",    type = "int8",   default = 0, min = 0, max = 1,
      description = "Ignore the touchscreen (dead or ghost-touching digitizer)" },
    { key = "tb_off",       type = "int8",   default = 0, min = 0, max = 1,
      description = "Ignore trackball movement and click" },
    { key = "nav_keys",     type = "string", default = "auto",
      options = { "auto", "off", "wasd", "ijkl" },
      description = "Letter keys that act as the trackball (auto = wasd when trackball off)" },
    { key = "key_map",      type = "string", default = "",
      description = "Key remapping, e.g. 'v1 $=ENTER 0=BACK'" },
    { key = "sticky_mods",  type = "int8",   default = 0, min = 0, max = 1,
      description = "One-shot Shift / Alt / Sym" },
    { key = "hi_contrast",  type = "int8",   default = 0, min = 0, max = 1,
      description = "High-contrast colours" },
    { key = "focus_strong", type = "int8",   default = 0, min = 0, max = 1,
      description = "Outline the focused control" },
    { key = "input_guard",  type = "int8",   default = 0, min = 0, max = 1,
      description = "Ignore chattering / stuck keyboard keys" },
    { key = "osk_on",       type = "int8",   default = 0, min = 0, max = 1,
      description = "On-screen action palette (Shift+Alt+O)" },
    { key = "focus_detail", type = "int8",   default = 0, min = 0, max = 1,
      description = "Enlarged readout of the focused control" },
    { key = "toast_secs",   type = "int32",  default = -1, min = -1, max = 600,
      description = "Toast duration: -1 default, 0 until dismissed, N seconds" },

    -- ---- Audio ------------------------------------------------------
    { key = "audio_volume",      type = "int32", default = 100, min = 0, max = 100,
      description = "Master audio volume (0-100)" },
    { key = "ui_sounds_on", type = "int8",  default = 1,  min = 0, max = 1,
      description = "UI feedback sounds (taps, toggles, transitions)" },
    { key = "notif_snd",    type = "int8",  default = 1,  min = 0, max = 1,
      description = "Notification sounds (DM, mention, channel message)" },

    -- ---- GPS --------------------------------------------------------
    { key = "gps_enabled",   type = "int8",   default = 1, min = 0, max = 1,
      description = "GPS master switch (receiver used at all)" },
    { key = "gps_mode",      type = "string", default = "demand",
      options = { "demand", "always" },
      description = "GPS power while enabled: on demand or always on" },
    { key = "gps_sync_mode", type = "string", default = "boot",
      options = { "never", "boot", "hourly" },
      description = "When the system clock syncs from GPS: never, at boot, hourly" },

    -- ---- NTP --------------------------------------------------------
    { key = "ntp_on",        type = "int8",   default = 1, min = 0, max = 1,
      description = "SNTP client enabled (clock-sync over Wi-Fi)" },
    { key = "ntp_preset",    type = "string", default = "pool",
      options = { "pool", "google", "cloudflare", "nist", "windows", "custom" },
      description = "Which NTP server preset to trust (or 'custom')" },
    { key = "ntp_custom",    type = "string", default = "",
      description = "Hostname when ntp_preset is 'custom'" },

    -- ---- Services / state -------------------------------------------
    { key = "theme",           type = "string", default = "",
      description = "Last selected map theme" },
    { key = "map_default",     type = "string", default = "",
      description = "Default map archive path (per-archive views: map_v_<hash>)" },
    { key = "map_peer_inf",    type = "string", default = "1",
      options = { "0", "1" },
      description = "Map: show repeaters and room servers as pins" },
    { key = "map_peer_con",    type = "string", default = "1",
      options = { "0", "1" },
      description = "Map: show my contacts as pins" },
    { key = "map_peer_all",    type = "string", default = "0",
      options = { "0", "1" },
      description = "Map: show every heard chat node (privacy-aware off by default)" },
    { key = "map_peer_stale",  type = "string", default = "0",
      options = { "0", "1" },
      description = "Map: include peers last heard 1-7 days ago (rendered dim)" },
    { key = "joined_channels", type = "string", default = "", secret = true,
      description = "Semicolon-separated channel list (edit with care)" },
    { key = "contacts_v1",     type = "string", default = "",
      description = "Contact list blob (edit with care)" },
    { key = "tb_mode",         type = "string", default = "",
      description = "Trackball mode (arrow/pointer/scroll)" },
    { key = "upd_check",       type = "string", default = "1",
      options = { "0", "1" },
      description = "Check for firmware updates in the background while Wi-Fi is up" },
    { key = "ble_on",          type = "string", default = "0",
      options = { "0", "1" },
      description = "Bluetooth link for the MeshCore phone apps (1 = on; takes effect at boot)" },
    { key = "wifi_idle_off",   type = "int32",  default = 0, min = 0, max = 1440,
      description = "Minutes without a network user before Wi-Fi turns off (0 = never)" },
    { key = "wifi_modem_slp",  type = "string", default = "0",
      options = { "0", "1" },
      description = "Wi-Fi power saving: the radio dozes between beacons while nothing uses the network (1 = on)" },
    { key = "touch_mode",      type = "string", default = "direct",
      options = { "direct", "mouse" },
      description = "Touch input style: direct tap or relative cursor (mouse mode)" },
    { key = "scroll_fling",    type = "string", default = "1",
      options = { "0", "1" },
      description = "Momentum scrolling after a touch swipe (1 = on)" },

    { key = "hub_url", type = "string", default = "",
      description = "Home hub address for coverage log uploads, e.g. http://192.168.1.10:8080" },
    { key = "sigt_flood_s", type = "string", default = "30",
      description = "Signal test flood-mode ping interval in seconds (30..300)" },
    { key = "sigt_log", type = "string", default = "1", options = { "0", "1" },
      description = "Signal test writes a GPS coverage log (1 = on)" },
    { key = "sigt_track", type = "string", default = "0", options = { "0", "1" },
      description = "Signal test also records a GPS track (1 = on)" },

    -- ---- Secrets (masked in the dev prefs editor) ----
    { key = "wifi_password", type = "string", default = "", secret = true,
      description = "Password of the last joined Wi-Fi network" },
    { key = "hub_cov_tok", type = "string", default = "", secret = true,
      description = "Home hub coverage upload token (homehub.py init, coverage.token)" },
    -- lock_secret (lock screen hash) is deliberately not registered:
    -- registering would offer "Reset to default" in the prefs editor,
    -- writing a blank hash. is_secret() masks it by name.
}

local by_key = {}
for _, e in ipairs(ENTRIES) do by_key[e.key] = e end

-- Public accessors ----------------------------------------------------

--- Return the canonical preference descriptor array; treat as read-only.
--- @function all()
function registry.all()
    return ENTRIES
end

--- Return the registered descriptor for key or nil.
--- @function get(key)
function registry.get(key)
    return by_key[key]
end

--- Return whether key is registered as a firmware preference.
--- @function is_system(key)
function registry.is_system(key)
    return by_key[key] ~= nil
end

-- Substrings that mark an unregistered key as probably secret. Errs on
-- the side of masking: a harmless pref like nav_keys being hidden costs
-- one Alt+Enter, a leaked password cannot be taken back.
local SECRET_HINTS = { "pass", "secret", "pin", "key", "token", "psk" }

--- Return whether the value of key should be masked in UIs: either the
--- registry marks it `secret = true`, or (for unregistered keys) its
--- name contains one of SECRET_HINTS.
--- @function is_secret(key)
function registry.is_secret(key)
    if type(key) ~= "string" then return false end
    local e = by_key[key]
    if e then return e.secret == true end
    local k = key:lower()
    for _, h in ipairs(SECRET_HINTS) do
        if k:find(h, 1, true) then return true end
    end
    return false
end

--- Write the registered default back to NVS. Returns false if the key
--- isn't in the registry (nothing to reset to).
--- We remove the key first so set_pref always creates a fresh NVS
--- entry of the default's type — otherwise a pre-existing wrong-type
--- entry (e.g. a number that was stored as a string by older code)
--- can survive the overwrite.
--- @function reset(key)
function registry.reset(key)
    local entry = by_key[key]
    if not entry then return false end
    ez.storage.remove_pref(entry.key)
    ez.storage.set_pref(entry.key, entry.default)
    return true
end

--- Enumerate every NVS pref not in the registry. Returned entries
--- mirror the shape of ez.storage.list_prefs(): { key, type }.
--- @function list_user_prefs()
function registry.list_user_prefs()
    local out = {}
    if not ez.storage.list_prefs then return out end
    for _, entry in ipairs(ez.storage.list_prefs()) do
        if not by_key[entry.key] then
            out[#out + 1] = entry
        end
    end
    return out
end

--- Return the registered keys whose entries are present in NVS and the
--- registered keys that have never been written. Useful for showing
--- "currently active" vs "at default" in the editor.
--- @function classify_system()
function registry.classify_system()
    if not ez.storage.list_prefs then
        return { stored = {}, unstored = ENTRIES }
    end
    local stored_keys = {}
    for _, entry in ipairs(ez.storage.list_prefs()) do
        stored_keys[entry.key] = true
    end
    local stored, unstored = {}, {}
    for _, e in ipairs(ENTRIES) do
        if stored_keys[e.key] then
            stored[#stored + 1] = e
        else
            unstored[#unstored + 1] = e
        end
    end
    return { stored = stored, unstored = unstored }
end

return registry
