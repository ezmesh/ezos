// Pref schema, mirroring lua/services/prefs_registry.lua exactly. The Lua
// registry is the source of truth; if it grows or changes, update this file
// in the same commit. A future improvement is to parse the Lua file at
// build time via a Vite plugin, but the registry changes rarely enough that
// hand-mirroring is fine for now -- and keeps the build hermetic.

export type PrefType =
    | "int8"
    | "uint8"
    | "int16"
    | "uint16"
    | "int32"
    | "uint32"
    | "int64"
    | "uint64"
    | "string";

export interface PrefDef {
    key: string;
    type: PrefType;
    default: string | number;
    description: string;
    options?: string[];
    min?: number;
    max?: number;
}

// Pref key the device checks to know whether to launch onboarding. Setting
// this in the seeded NVS image makes the device boot straight to the
// desktop the first time.
export const ONBOARDED_PREF = "onboarded";

// Pref key for the POSIX TZ string. Read on every boot by lua/boot.lua:103
// and applied via ez.system.set_timezone.
export const TZ_POSIX_PREF = "tz_posix";

// Mesh node name lives in the `meshcore` NVS namespace (see
// src/mesh/identity.cpp), keyed by "nodename".
export const NODE_NAME_PREF = "nodename";

export const PREFS: PrefDef[] = [
    { key: "repeat_mode", type: "string", default: "off", options: ["off", "charging", "always"], description: "Mesh repeater power gate" },
    // Display
    { key: "screen_bright", type: "int32", default: 200, min: 10, max: 255,
      description: "LCD backlight brightness" },
    { key: "kb_backlight",  type: "int32", default: 0, min: 0, max: 255,
      description: "Keyboard backlight brightness" },
    { key: "kb_bl_secs",    type: "int32", default: 10, min: 0, max: 600,
      description: "Keyboard backlight off after N s without input (0 = stay lit)" },
    { key: "accent_color",  type: "int32", default: 0,
      description: "Accent colour (RGB565, 0 = Mint)" },
    { key: "text_size",     type: "string", default: "normal",
      options: ["normal", "large", "xlarge"],
      description: "UI text size (Accessibility > Text size)" },

    // Wallpaper
    { key: "wallpaper",      type: "string", default: "synthwave",
      description: "Built-in wallpaper name" },

    // Audio
    { key: "audio_volume",   type: "int32", default: 100, min: 0, max: 100,
      description: "Master audio volume" },
    { key: "ui_sounds_on",   type: "int8",  default: 1, min: 0, max: 1,
      description: "UI feedback sounds" },
    { key: "notif_snd",      type: "int8",  default: 1, min: 0, max: 1,
      description: "Notification sounds (DM, mention, channel message)" },

    // GPS
    { key: "gps_enabled",    type: "int8",   default: 1, min: 0, max: 1,
      description: "GPS master switch (receiver used at all)" },
    { key: "gps_mode",       type: "string", default: "demand",
      options: ["demand", "always"],
      description: "GPS power while enabled (on demand / always on)" },
    { key: "gps_sync_mode",  type: "string", default: "boot",
      options: ["never", "boot", "hourly"],
      description: "When the system clock syncs from GPS: never, at boot, hourly" },

    // NTP
    { key: "ntp_on",         type: "int8",   default: 1, min: 0, max: 1,
      description: "SNTP client enabled" },
    { key: "ntp_preset",     type: "string", default: "pool",
      options: ["pool", "google", "cloudflare", "nist", "windows", "custom"],
      description: "NTP server preset" },

    // Saved channel history (lua/services/channels.lua, ch_p_<name>).
    // Only #Public has a fixed key; other channels are opted in on device.
    { key: "ch_p__Public",   type: "string", default: "0", options: ["0", "1"],
      description: "Save #Public history encrypted across reboots" },

    // Accessibility / hardware-defect input fallbacks
    // (lua/services/accessibility.lua). key_map is validated separately by
    // validateKeyMap() below because its grammar is more than an enum.
    { key: "touch_off",      type: "int8",   default: 0, min: 0, max: 1,
      description: "Ignore the touchscreen" },
    { key: "tb_off",         type: "int8",   default: 0, min: 0, max: 1,
      description: "Ignore trackball movement and click" },
    { key: "nav_keys",       type: "string", default: "auto",
      options: ["auto", "off", "wasd", "ijkl"],
      description: "Letter keys that act as the trackball" },
    { key: "key_map",        type: "string", default: "",
      description: "Key remapping, e.g. 'v1 $=ENTER 0=BACK'" },
    { key: "sticky_mods",    type: "int8",   default: 0, min: 0, max: 1,
      description: "One-shot Shift / Alt / Sym" },
    { key: "hi_contrast",    type: "int8",   default: 0, min: 0, max: 1,
      description: "High-contrast colours" },
    { key: "focus_strong",   type: "int8",   default: 0, min: 0, max: 1,
      description: "Outline the focused control" },
    { key: "input_guard",    type: "int8",   default: 0, min: 0, max: 1,
      description: "Ignore chattering / stuck keyboard keys" },
    { key: "osk_on",         type: "int8",   default: 0, min: 0, max: 1,
      description: "On-screen action palette (Shift+Alt+O)" },
    { key: "focus_detail",   type: "int8",   default: 0, min: 0, max: 1,
      description: "Enlarged readout of the focused control" },
    { key: "toast_secs",     type: "int32",  default: -1, min: -1, max: 600,
      description: "Toast duration (-1 default, 0 until dismissed)" },

    // Touch
    { key: "touch_mode",     type: "string", default: "direct",
      options: ["direct", "mouse"],
      description: "Touch input style" },
    { key: "scroll_fling",   type: "string", default: "1",
      options: ["0", "1"],
      description: "Momentum scrolling after a touch swipe" },

    // Theme (used by the map renderer; also consumed by the on-device
    // theme system as a hint of what the user last picked).
    { key: "theme",          type: "string", default: "",
      description: "UI theme" },

    // Onboarding-controlled prefs that don't appear in prefs_registry but
    // are written by the onboarding screens directly.
    { key: "radio_freq_mhz", type: "string", default: "869.618",
      description: "LoRa carrier frequency (MHz)" },
    // Radio modulation, path hash size and flood scope
    // (lua/services/radio_params.lua). Defaults are the Dutch MeshCore set.
    { key: "radio_bw",       type: "string", default: "62.5",
      options: ["7.8", "10.4", "15.6", "20.8", "31.25", "41.7", "62.5", "125", "250", "500"],
      description: "LoRa bandwidth (kHz)" },
    { key: "radio_sf",       type: "string", default: "7",
      options: ["5", "6", "7", "8", "9", "10", "11", "12"],
      description: "LoRa spreading factor" },
    { key: "radio_cr",       type: "string", default: "5",
      options: ["5", "6", "7", "8"],
      description: "LoRa coding rate (4/x)" },
    { key: "radio_profile",  type: "string", default: "meshcore",
      options: ["meshcore", "meshtastic"],
      description: "Air protocol the radio is tuned to (use Tools > Meshtastic to switch)" },
    { key: "mt_region",      type: "string", default: "EU_868",
      description: "Meshtastic region (frequency band)" },
    { key: "mt_preset",      type: "string", default: "LongFast",
      description: "Meshtastic modem preset" },
    { key: "mt_channels",    type: "string", default: "",
      description: "Meshtastic channels: name|base64 key;... (first = primary)" },
    { key: "path_hash",      type: "string", default: "2",
      options: ["1", "2", "3"],
      description: "Path hash bytes per hop for packets we originate" },
    { key: "region",         type: "string", default: "nl",
      description: "Default flood scope (MeshCore region); * = unscoped" },
    { key: "move_mode",      type: "string", default: "auto",
      options: ["auto", "on", "off"],
      description: "Moving mode: skip stale DM routes while travelling (auto = GPS)" },
    { key: "mesh_time",      type: "string", default: "clock",
      options: ["clock", "counter"],
      description: "On-air timestamps: wall clock when set, or counter only" },
    { key: "tx_throttle_ms", type: "int32", default: 400, min: 50, max: 2000,
      description: "Tx queue drain interval (ms)" },

    // WiFi (set by lua/screens/settings/wifi_settings.lua, consumed by
    // lua/boot.lua's auto-connect at line 548).
    { key: "wifi_ssid",      type: "string", default: "",
      description: "WiFi SSID for auto-connect at boot" },
    { key: "wifi_password",  type: "string", default: "",
      description: "WiFi password for auto-connect at boot" },
    { key: "dev_mode",       type: "string", default: "0", options: ["0", "1"],
      description: "Developer mode: show the Diagnostics and Dev menu tabs" },
    { key: "ble_on",         type: "string", default: "0", options: ["0", "1"],
      description: "Bluetooth link for the MeshCore phone apps (1 = on; takes effect at boot)" },
    { key: "wifi_idle_off",  type: "int32", default: 0, min: 0, max: 1440,
      description: "Minutes without a network user before WiFi turns off (0 = never)" },
    { key: "wifi_modem_slp", type: "string", default: "0", options: ["0", "1"],
      description: "WiFi power saving: the radio dozes between beacons while nothing uses the network (1 = on)" },
];

export const PREF_BY_KEY: Map<string, PrefDef> = new Map(
    PREFS.map((p) => [p.key, p]),
);

// Radio presets (frequency, BW, SF, CR, path hash, region) live in
// ./radio_presets.ts, mirroring lua/services/radio_presets.lua.

// Region names: mirrors scope::validName in src/mesh/region_scope.h.
export function validateRegion(v: string): string | null {
    const name = v.startsWith("#") ? v.slice(1) : v;
    if (v === "*" || v === "") return null;
    if (name.length === 0 || name.length > 29) return "1..29 characters";
    if (!/^[A-Za-z0-9_-]+$/.test(name)) return "letters, digits, - and _ only";
    return null;
}

export const TX_THROTTLES: Array<{ ms: number; label: string }> = [
    { ms: 200, label: "Fast (200 ms)" },
    { ms: 400, label: "Default (400 ms)" },
    { ms: 800, label: "Conservative (800 ms)" },
];

// Timezones mirror lua/util/timezones.lua exactly. The on-device Time
// settings screen uses the same list, so seeded values will round-trip
// through the picker without showing "Custom".
export const TIMEZONES: Array<{ label: string; tz: string }> = [
    { label: "UTC",                        tz: "UTC0" },
    { label: "Amsterdam / Paris / Berlin", tz: "CET-1CEST,M3.5.0,M10.5.0/3" },
    { label: "London",                     tz: "GMT0BST,M3.5.0/1,M10.5.0" },
    { label: "Athens",                     tz: "EET-2EEST,M3.5.0/3,M10.5.0/4" },
    { label: "Moscow",                     tz: "MSK-3" },
    { label: "New York",                   tz: "EST5EDT,M3.2.0,M11.1.0" },
    { label: "Chicago",                    tz: "CST6CDT,M3.2.0,M11.1.0" },
    { label: "Denver",                     tz: "MST7MDT,M3.2.0,M11.1.0" },
    { label: "Los Angeles",                tz: "PST8PDT,M3.2.0,M11.1.0" },
    { label: "Tokyo",                      tz: "JST-9" },
    { label: "Sydney",                     tz: "AEST-10AEDT,M10.1.0,M4.1.0/3" },
];

// Accent colour presets, mirroring theme.ACCENT_PRESETS in
// lua/ezui/theme.lua. RGB565 values; 0 selects Mint, the device default.
export const ACCENT_PRESETS: Array<{ label: string; rgb565: number }> = [
    { label: "Mint",    rgb565: 0 },
    { label: "Sky",     rgb565: 0x865f },
    { label: "Iris",    rgb565: 0xad3f },
    { label: "Orchid",  rgb565: 0xe51e },
    { label: "Lime",    rgb565: 0xc74e },
    { label: "Frost",   rgb565: 0xd71d },
];

// key_map grammar, mirroring parse_key_map() in
// lua/services/accessibility.lua: whitespace-separated `<src>=<dst>`
// tokens with an optional leading `v1`. <src> is one printable ASCII
// character; <dst> is one printable character or a target name.
export const KEY_MAP_TARGETS = [
    "ENTER", "BACK", "UP", "DOWN", "LEFT", "RIGHT",
    "SPACE", "ALT", "SHIFT", "SYM", "MENU", "NEXT", "PREV", "PALETTE",
] as const;
export const KEY_MAP_MAX_ENTRIES = 32;
export const KEY_MAP_MAX_LEN = 200;

function printable(code: number): boolean {
    return code >= 0x21 && code <= 0x7e;
}

/** Returns null when `s` is a valid key_map, otherwise an error message. */
export function validateKeyMap(s: string): string | null {
    if (s === "") return null;
    if (s.length > KEY_MAP_MAX_LEN) return "too long";
    const tokens = s.split(/\s+/).filter((t) => t !== "");
    let n = 0;
    for (let i = 0; i < tokens.length; i++) {
        const tok = tokens[i];
        if (i === 0 && tok.toLowerCase() === "v1") continue;
        n++;
        const src = tok.charCodeAt(0);
        const dst = tok.slice(2);
        if (tok[1] !== "=" || dst === "") return `bad entry '${tok}'`;
        if (!printable(src)) return `bad key in '${tok}'`;
        if (dst.length === 1) {
            if (!printable(dst.charCodeAt(0))) return `bad target in '${tok}'`;
        } else if (!(KEY_MAP_TARGETS as readonly string[]).includes(dst.toUpperCase())) {
            return `unknown target '${dst}'`;
        }
    }
    if (n > KEY_MAP_MAX_ENTRIES) return "too many entries";
    return null;
}
