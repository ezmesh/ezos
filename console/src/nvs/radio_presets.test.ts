// Run with: npx tsx src/nvs/radio_presets.test.ts (from console/)
//
// Checks that the flasher's preset list equals the one the firmware ships
// in lua/services/radio_presets.lua.

import { readFileSync } from "node:fs";
import { RADIO_PRESETS, presetFor, presetPrefs } from "./radio_presets";

let failures = 0;
function assert(cond: unknown, msg: string) {
    if (!cond) { console.error("FAIL:", msg); failures++; } else console.log("ok  :", msg);
}

const src = readFileSync(new URL("../../../lua/services/radio_presets.lua", import.meta.url), "utf8");
const rows = [...src.matchAll(/^\s*\{ (id = .*) \},\s*$/gm)].map((m) => {
    const o: Record<string, string | number> = {};
    for (const kv of m[1].matchAll(/(\w+) = ("[^"]*"|[\d.]+)/g)) {
        o[kv[1]] = kv[2].startsWith('"') ? kv[2].slice(1, -1) : Number(kv[2]);
    }
    return o;
});

assert(rows.length > 0, `parsed ${rows.length} presets from the Lua list`);
assert(rows.length === RADIO_PRESETS.length, "same number of presets in Lua and TS");
for (let i = 0; i < rows.length; i++) {
    const t = RADIO_PRESETS[i] as any;
    const l: any = rows[i];
    const same = t && Object.keys({ ...l, ...t }).every((k) => l[k] === t[k]);
    assert(same, `preset ${l.id} matches`);
}
assert(new Set(RADIO_PRESETS.map((p) => p.id)).size === RADIO_PRESETS.length, "ids are unique");
assert(RADIO_PRESETS.every((p) => /^[\x20-\x7e]+$/.test(p.label)), "labels are ASCII");

const nl = presetPrefs(RADIO_PRESETS.find((p) => p.id === "nl")!);
assert(nl.radio_freq_mhz === "869.618" && nl.path_hash === "2" && nl.region === "nl", "nl prefs");
assert(presetFor({ ...nl }) === "nl", "NL values map back to nl");
assert(presetFor({ ...nl, radio_sf: "9" }) === null, "changed SF is Custom");

if (failures) { console.error(`${failures} failure(s)`); process.exit(1); }
