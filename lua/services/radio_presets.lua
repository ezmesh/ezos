-- radio_presets: LoRa presets offered in Settings > Radio, the onboarding
-- wizard and the web flasher.
--
-- Source: the "suggested radio settings" list of the official MeshCore
-- configuration tool, https://config.meshcore.io/ (src/gui.js fetches it
-- from https://api.meshcore.nz/api/v1/config, key
-- config.suggested_radio_settings.entries, retrieved 2026-12-20). Each
-- entry there carries title, frequency, bandwidth, spreading_factor,
-- coding_rate and an optional network_settings.path_hash_size. Entries
-- the source itself labels "Deprecated" are left out. Nothing here is
-- invented: a field the source does not set (path_hash) is omitted and
-- applying the preset leaves that pref alone.
--
-- Exception: "nl" (Netherlands) additionally sets path_hash = 2 and
-- region = "nl". The source's Netherlands entry has the same frequency,
-- BW, SF and CR but no path hash or region; those two come from the Dutch
-- MeshCore community settings ezOS has always defaulted to.
--
-- Units: freq MHz, bw kHz, cr is the denominator of 4/x (5..8).
-- console/src/nvs/radio_presets.ts mirrors this list; the console test
-- (src/nvs/radio_presets.test.ts) parses this file and fails on drift.

--- @field PRESETS
--- Array of presets { id, label, freq, bw, sf, cr, path_hash?, region? }. This module returns the array itself; use services.radio_params.PRESETS.

return {
    { id = "nl", label = "Netherlands", freq = 869.618, bw = 62.5, sf = 7, cr = 5, path_hash = 2, region = "nl" },
    { id = "australia", label = "Australia", freq = 915.8, bw = 250, sf = 10, cr = 5, path_hash = 2 },
    { id = "australia_narrow", label = "Australia (Narrow)", freq = 916.575, bw = 62.5, sf = 7, cr = 7, path_hash = 2 },
    { id = "australia_mid", label = "Australia (Mid)", freq = 915.075, bw = 125, sf = 9, cr = 5, path_hash = 2 },
    { id = "australia_sa_wa", label = "Australia: SA, WA", freq = 923.125, bw = 62.5, sf = 8, cr = 8, path_hash = 2 },
    { id = "australia_qld", label = "Australia: QLD", freq = 923.125, bw = 62.5, sf = 8, cr = 5, path_hash = 2 },
    { id = "brazil", label = "Brazil", freq = 923.125, bw = 62.5, sf = 8, cr = 8 },
    { id = "canada", label = "Canada", freq = 910.525, bw = 62.5, sf = 7, cr = 5, path_hash = 3 },
    { id = "costa_rica", label = "Costa Rica", freq = 910.525, bw = 125, sf = 11, cr = 5 },
    { id = "eu_uk_narrow", label = "EU/UK (Narrow)", freq = 869.618, bw = 62.5, sf = 8, cr = 8 },
    { id = "czech_republic_narrow", label = "Czech Republic (Narrow)", freq = 869.432, bw = 62.5, sf = 7, cr = 5, path_hash = 2 },
    { id = "eu_433mhz_long_range", label = "EU 433MHz (Long Range)", freq = 433.65, bw = 250, sf = 11, cr = 5 },
    { id = "eu_433mhz_narrow", label = "EU 433MHz (Narrow)", freq = 433.65, bw = 62.5, sf = 8, cr = 8 },
    { id = "hungary", label = "Hungary", freq = 869.618, bw = 62.5, sf = 7, cr = 5, path_hash = 2 },
    { id = "netherlands_limburg", label = "Netherlands (Limburg)", freq = 869.618, bw = 62.5, sf = 8, cr = 8, path_hash = 2 },
    { id = "new_zealand_narrow", label = "New Zealand (Narrow)", freq = 917.375, bw = 62.5, sf = 7, cr = 5, path_hash = 2 },
    { id = "new_zealand_gisborne", label = "New Zealand (Gisborne)", freq = 917.375, bw = 250, sf = 11, cr = 5, path_hash = 1 },
    { id = "portugal_433", label = "Portugal 433", freq = 433.375, bw = 62.5, sf = 9, cr = 6, path_hash = 2 },
    { id = "portugal_868", label = "Portugal 868", freq = 869.618, bw = 62.5, sf = 7, cr = 6, path_hash = 2 },
    { id = "slovakia", label = "Slovakia", freq = 869.618, bw = 62.5, sf = 7, cr = 5, path_hash = 2 },
    { id = "switzerland", label = "Switzerland", freq = 869.618, bw = 62.5, sf = 8, cr = 8 },
    { id = "thailand", label = "Thailand", freq = 921, bw = 62.5, sf = 7, cr = 5 },
    { id = "usa", label = "USA", freq = 910.525, bw = 62.5, sf = 7, cr = 5 },
    { id = "usa_southern_california", label = "USA - Southern California", freq = 927.875, bw = 62.5, sf = 7, cr = 5, path_hash = 3 },
    { id = "vietnam_narrow", label = "Vietnam (Narrow)", freq = 920.25, bw = 62.5, sf = 8, cr = 5 },
}
