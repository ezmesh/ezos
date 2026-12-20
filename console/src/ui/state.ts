// Shared wizard state. One object, passed by reference into every step so
// the user can navigate back-and-forth without losing input.

import type { Release, FlashImage } from "../github/releases";

export type Step =
    | "compat"
    | "welcome"
    | "release"
    | "variant"
    | "wizard"
    | "flash"
    | "done";

export type Variant = "full" | "app";

export interface WizardValues {
    // Identity
    nodename: string;
    callsign: string;

    // Mesh / radio
    radio_freq_mhz: string;
    radio_bw: string;
    radio_sf: string;
    radio_cr: string;
    path_hash: string;
    region: string;
    tx_throttle_ms: number;

    // Network
    wifi_ssid: string;
    wifi_password: string;
    ntp_on: number;
    tz_posix: string;

    // Display
    theme: string;
    accent_color: number;
    text_size: string;
    wallpaper: string;
    screen_bright: number;

    // Audio
    audio_volume: number;
    ui_sounds_on: number;

    // Accessibility & input hardware (lua/services/accessibility.lua)
    touch_off: number;
    tb_off: number;
    nav_keys: string;
    key_map: string;
    sticky_mods: number;
    hi_contrast: number;
    focus_detail: number;
    input_guard: number;
    osk_on: number;
    focus_strong: number;
    toast_secs: number;
}

export function defaultWizardValues(): WizardValues {
    return {
        nodename: "",
        callsign: "",
        // MeshCore NL defaults, match lua/services/radio_params.lua.
        radio_freq_mhz: "869.618",
        radio_bw: "62.5",
        radio_sf: "7",
        radio_cr: "5",
        path_hash: "2",
        region: "nl",
        tx_throttle_ms: 400,
        wifi_ssid: "",
        wifi_password: "",
        ntp_on: 1,
        tz_posix: "UTC0",
        theme: "dark",
        accent_color: 0,
        text_size: "normal",
        wallpaper: "synthwave",
        screen_bright: 200,
        audio_volume: 100,
        ui_sounds_on: 1,
        touch_off: 0,
        tb_off: 0,
        nav_keys: "auto",
        key_map: "",
        sticky_mods: 0,
        hi_contrast: 0,
        focus_detail: 0,
        input_guard: 0,
        osk_on: 0,
        focus_strong: 0,
        toast_secs: -1,
    };
}

export interface AppState {
    step: Step;
    release: Release | null;
    images: FlashImage | null;
    variant: Variant;
    /**
     * Full-chip erase before writing. Routed to
     * `esptool-js`'s `loader.eraseFlash()`, which wipes the entire
     * 16 MB chip -- bootloader, partition table, NVS, identity, OTA
     * slots, the lot. Only meaningful with `variant === "full"`; the
     * UI keeps this unchecked and disabled for `app` to avoid wiping
     * the bootloader without rewriting it.
     */
    eraseAll: boolean;
    seedPrefs: boolean;
    wizard: WizardValues;
}

export function makeState(): AppState {
    return {
        step: "compat",
        release: null,
        images: null,
        variant: "full",
        eraseAll: false,
        seedPrefs: true,
        wizard: defaultWizardValues(),
    };
}

/**
 * Build the flat seed dict the NVS encoder consumes. Skips empty strings
 * so the encoder doesn't emit zero-length STR entries.
 */
export function buildSeedValues(s: AppState): Record<string, string | number> {
    const w = s.wizard;
    const out: Record<string, string | number> = {
        onboarded: "1",
        // Stamp the migration tracker so on-device migrations don't replay
        // against a fresh install. The string stays empty if we don't know
        // a version yet; lua/services/migrations.lua treats empty as
        // "never migrated" and just stamps the current version on boot.
    };
    if (w.nodename)        out.nodename = w.nodename;
    if (w.callsign)        out.callsign = w.callsign;
    if (w.radio_freq_mhz)  out.radio_freq_mhz = w.radio_freq_mhz;
    if (w.radio_bw)        out.radio_bw = w.radio_bw;
    if (w.radio_sf)        out.radio_sf = w.radio_sf;
    if (w.radio_cr)        out.radio_cr = w.radio_cr;
    if (w.path_hash)       out.path_hash = w.path_hash;
    // Empty region means unscoped, which the device stores as "*".
    out.region = w.region.trim() === "" ? "*" : w.region.trim().replace(/^#/, "");
    out.tx_throttle_ms = w.tx_throttle_ms;
    if (w.wifi_ssid)       out.wifi_ssid = w.wifi_ssid;
    if (w.wifi_password)   out.wifi_password = w.wifi_password;
    out.ntp_on = w.ntp_on;
    if (w.tz_posix)        out.tz_posix = w.tz_posix;
    if (w.theme)           out.theme = w.theme;
    out.accent_color = w.accent_color;
    if (w.text_size === "large" || w.text_size === "xlarge") out.text_size = w.text_size;
    if (w.wallpaper)       out.wallpaper = w.wallpaper;
    out.screen_bright = w.screen_bright;
    out.audio_volume = w.audio_volume;
    out.ui_sounds_on = w.ui_sounds_on;
    // Accessibility prefs are only written when they differ from the
    // device default, so an untouched section adds nothing to the image.
    if (w.touch_off)               out.touch_off = 1;
    if (w.tb_off)                  out.tb_off = 1;
    if (w.nav_keys !== "auto")     out.nav_keys = w.nav_keys;
    if (w.key_map.trim())          out.key_map = w.key_map.trim();
    if (w.sticky_mods)             out.sticky_mods = 1;
    if (w.hi_contrast)             out.hi_contrast = 1;
    if (w.focus_strong)            out.focus_strong = 1;
    if (w.focus_detail)            out.focus_detail = 1;
    if (w.input_guard)             out.input_guard = 1;
    if (w.osk_on)                  out.osk_on = 1;
    if (w.toast_secs !== -1)       out.toast_secs = w.toast_secs;
    return out;
}

/**
 * One-paragraph description of how the device will be operated with the
 * selected accessibility options: which input moves focus, and how to get
 * back to the settings page. Shown live in the wizard.
 */
export function describeInputRoutes(w: WizardValues): string {
    const nav =
        w.nav_keys === "wasd" || (w.nav_keys === "auto" && w.tb_off)
            ? "W/A/S/D move focus, E/Q jump to next/previous control"
            : w.nav_keys === "ijkl"
            ? "I/J/K/L move focus, O/U jump to next/previous control"
            : null;
    const parts: string[] = [];
    if (!w.tb_off) parts.push("Trackball moves focus.");
    if (nav) parts.push(`${nav} (outside text fields).`);
    if (!w.touch_off) parts.push("Touch taps controls.");
    if (w.tb_off && !nav) {
        parts.push(
            "Warning: trackball off and keyboard navigation off -- only touch can move focus.",
        );
    }
    if (w.tb_off && w.touch_off && !nav) {
        parts.push("Nothing can move focus; pick a navigation preset.");
    }
    parts.push(
        "Shift+Alt+A opens Settings > Accessibility from any screen" +
            (w.sticky_mods ? " (tap Shift, Alt, then A)." : "."),
    );
    if (w.osk_on) {
        parts.push("Shift+Alt+O opens the on-screen action palette (Enter, Back, arrows, characters).");
    }
    return parts.join(" ");
}
