// Radio presets for the flasher's radio card. Mirrors
// lua/services/radio_presets.lua (the single list the device uses); the
// test in radio_presets.test.ts parses that file and fails on any drift.
//
// Source: the official MeshCore configuration tool's "suggested radio
// settings", https://config.meshcore.io/ (it fetches
// https://api.meshcore.nz/api/v1/config, retrieved 2026-12-20). Entries
// the source labels "Deprecated" are omitted. `nl` also sets path_hash 2
// and region "nl" from the Dutch MeshCore community settings.

export interface RadioPreset {
    id: string;
    label: string;
    freq: number; // MHz
    bw: number; // kHz
    sf: number;
    cr: number; // denominator of 4/x
    path_hash?: number; // omitted = leave the pref unchanged
    region?: string; // omitted = leave the pref unchanged
}

export const RADIO_PRESETS: RadioPreset[] = [
    { id: "nl", label: "Netherlands", freq: 869.618, bw: 62.5, sf: 7, cr: 5, path_hash: 2, region: "nl" },
    { id: "australia", label: "Australia", freq: 915.8, bw: 250, sf: 10, cr: 5, path_hash: 2 },
    { id: "australia_narrow", label: "Australia (Narrow)", freq: 916.575, bw: 62.5, sf: 7, cr: 7, path_hash: 2 },
    { id: "australia_mid", label: "Australia (Mid)", freq: 915.075, bw: 125, sf: 9, cr: 5, path_hash: 2 },
    { id: "australia_sa_wa", label: "Australia: SA, WA", freq: 923.125, bw: 62.5, sf: 8, cr: 8, path_hash: 2 },
    { id: "australia_qld", label: "Australia: QLD", freq: 923.125, bw: 62.5, sf: 8, cr: 5, path_hash: 2 },
    { id: "brazil", label: "Brazil", freq: 923.125, bw: 62.5, sf: 8, cr: 8 },
    { id: "canada", label: "Canada", freq: 910.525, bw: 62.5, sf: 7, cr: 5, path_hash: 3 },
    { id: "costa_rica", label: "Costa Rica", freq: 910.525, bw: 125, sf: 11, cr: 5 },
    { id: "eu_uk_narrow", label: "EU/UK (Narrow)", freq: 869.618, bw: 62.5, sf: 8, cr: 8 },
    { id: "czech_republic_narrow", label: "Czech Republic (Narrow)", freq: 869.432, bw: 62.5, sf: 7, cr: 5, path_hash: 2 },
    { id: "eu_433mhz_long_range", label: "EU 433MHz (Long Range)", freq: 433.65, bw: 250, sf: 11, cr: 5 },
    { id: "eu_433mhz_narrow", label: "EU 433MHz (Narrow)", freq: 433.65, bw: 62.5, sf: 8, cr: 8 },
    { id: "hungary", label: "Hungary", freq: 869.618, bw: 62.5, sf: 7, cr: 5, path_hash: 2 },
    { id: "netherlands_limburg", label: "Netherlands (Limburg)", freq: 869.618, bw: 62.5, sf: 8, cr: 8, path_hash: 2 },
    { id: "new_zealand_narrow", label: "New Zealand (Narrow)", freq: 917.375, bw: 62.5, sf: 7, cr: 5, path_hash: 2 },
    { id: "new_zealand_gisborne", label: "New Zealand (Gisborne)", freq: 917.375, bw: 250, sf: 11, cr: 5, path_hash: 1 },
    { id: "portugal_433", label: "Portugal 433", freq: 433.375, bw: 62.5, sf: 9, cr: 6, path_hash: 2 },
    { id: "portugal_868", label: "Portugal 868", freq: 869.618, bw: 62.5, sf: 7, cr: 6, path_hash: 2 },
    { id: "slovakia", label: "Slovakia", freq: 869.618, bw: 62.5, sf: 7, cr: 5, path_hash: 2 },
    { id: "switzerland", label: "Switzerland", freq: 869.618, bw: 62.5, sf: 8, cr: 8 },
    { id: "thailand", label: "Thailand", freq: 921, bw: 62.5, sf: 7, cr: 5 },
    { id: "usa", label: "USA", freq: 910.525, bw: 62.5, sf: 7, cr: 5 },
    { id: "usa_southern_california", label: "USA - Southern California", freq: 927.875, bw: 62.5, sf: 7, cr: 5, path_hash: 3 },
    { id: "vietnam_narrow", label: "Vietnam (Narrow)", freq: 920.25, bw: 62.5, sf: 8, cr: 5 },
];

/** Pref values (strings, as stored in NVS) a preset writes. */
export function presetPrefs(p: RadioPreset): Record<string, string> {
    const out: Record<string, string> = {
        radio_freq_mhz: String(p.freq),
        radio_bw: String(p.bw),
        radio_sf: String(p.sf),
        radio_cr: String(p.cr),
    };
    if (p.path_hash !== undefined) out.path_hash = String(p.path_hash);
    if (p.region !== undefined) out.region = p.region;
    return out;
}

/** Id of the first preset whose values equal `w`, or null (Custom). */
export function presetFor(w: Record<string, any>): string | null {
    for (const p of RADIO_PRESETS) {
        if (Math.abs(Number(w.radio_freq_mhz) - p.freq) >= 0.001) continue;
        if (Number(w.radio_bw) !== p.bw || Number(w.radio_sf) !== p.sf) continue;
        if (Number(w.radio_cr) !== p.cr) continue;
        if (p.path_hash !== undefined && Number(w.path_hash) !== p.path_hash) continue;
        if (p.region !== undefined && w.region !== p.region) continue;
        return p.id;
    }
    return null;
}
