#!/usr/bin/env python3
"""Flash / RAM usage report for the T-Deck firmware.

Reads the partition table, the built image and the linker map of a
PlatformIO build and writes a Markdown report with what each part of the
firmware costs and how full each partition is. Optionally compares with
an earlier report (CI uses flash-usage.md from the rolling-test release) and adds a
delta column, so a PR shows what it changed.

Usage:
    python tools/size/size_report.py [--env t-deck-plus] \
        [--out docs/size/flash-usage.md] [--baseline OLD.md]

Static numbers only: runtime heap and LittleFS contents need a device
(Settings > Storage, ez.system.get_memory_info()).
"""

from __future__ import annotations

import argparse
import csv
import os
import re
import subprocess
import sys
from collections import defaultdict

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

# First matching rule wins. Matched against the input-object path from the
# linker map (archive + member, lowercased, forward slashes).
CATEGORIES = [
    ("Embedded Lua scripts", r"embedded_lua|lua_scripts"),
    ("Embedded docs", r"embedded_docs"),
    ("Fonts", r"/src/fonts/"),
    ("Contour wallpaper / boot logo", r"contour"),
    ("Lua VM", r"esp32lua|/lua/src/|liblua"),
    ("Bluetooth (NimBLE + controller)", r"nimble|libbt|btdm|/bt/"),
    ("WiFi stack (net80211, wpa, phy, lwip)", r"net80211|libpp\.a|wpa|libphy|librtc|lwip|esp_wifi|libmesh|libcore\.a|libespnow|esp_netif|coexist"),
    ("Crypto (mbedTLS / PSA)", r"mbedtls|mbedcrypto|psa_|libsodium|ed25519|curve25519"),
    ("Audio / mic", r"/audio/|mic\.cpp|es7210|i2s"),
    ("Graphics (LovyanGFX, PNG/JPEG)", r"lovyangfx|lgfx|pngdec|pngenc|jpegdec|jpegenc|tjpg"),
    ("Radio (RadioLib)", r"radiolib"),
    ("Filesystems (LittleFS, FAT, SD)", r"littlefs|fatfs|/sdmmc|vfs"),
    ("ezOS C++ (drivers, bindings, mesh)", r"/src/|/\.pio/build/[^/]+/src/"),
    ("Arduino core", r"arduino|framework-arduino"),
    ("libc / libstdc++ / gcc", r"libc\.a|libm\.a|libstdc\+\+|libgcc|libnosys|newlib"),
]
OTHER = "ESP-IDF and other libraries"

# Data that sits inside another object's sections, carved out by symbol
# name from firmware.elf: (category, symbol regex, category it is moved
# out of). The font bitmaps from tools/gen_bdf_font.py are headers that
# src/hardware/display.cpp includes.
SYMBOL_RULES = [
    ("Fonts", r"^(ArkPixel|Spleen|Cozette)\w*$", "ezOS C++ (drivers, bindings, mesh)"),
]

FLASH_SECTIONS = (".flash.text", ".flash.rodata", ".flash.appdesc", ".flash.rodata_noload")
IRAM_SECTIONS = (".iram0.text", ".iram0.vectors", ".iram0.data", ".iram0.bss")
DRAM_SECTIONS = (".dram0.data", ".dram0.bss")
# DRAM data and IRAM text are also stored in the image (loaded at boot).
INIT_SECTIONS = (".dram0.data", ".iram0.text", ".iram0.vectors", ".iram0.data",
                 ".rtc.text", ".rtc.data", ".rtc.force_fast", ".rtc.force_slow")

INPUT_RE = re.compile(r"^\s+(\.\S+\s+)?0x([0-9a-f]+)\s+0x([0-9a-f]+)\s+(\S.*)$")
INSEC_RE = re.compile(r"^\s(\.\S+)\s*$")
# Merged string literals (.rodata.*.str1.N): the linker deduplicates equal
# strings across objects and the map credits the whole merged block to the
# first object, so they get their own row instead of inflating one object.
MERGED_STRINGS = "Merged string constants (all objects)"
SECTION_RE = re.compile(r"^(\.[A-Za-z0-9_.]+)(?:\s+0x[0-9a-f]+\s+0x[0-9a-f]+)?\s*$")


def classify(path: str) -> str:
    if path == MERGED_STRINGS:
        return MERGED_STRINGS
    p = path.lower().replace("\\", "/")
    for name, rx in CATEGORIES:
        if re.search(rx, p):
            return name
    return OTHER


def parse_size(v: str) -> int:
    v = v.strip().upper()
    if v.startswith("0X"):
        return int(v, 16)
    mult = 1
    if v.endswith("K"):
        mult, v = 1024, v[:-1]
    elif v.endswith("M"):
        mult, v = 1024 * 1024, v[:-1]
    return int(v) * mult


def read_partitions(path: str):
    parts = []
    with open(path) as f:
        for row in csv.reader(line for line in f if line.strip() and not line.lstrip().startswith("#")):
            row = [c.strip() for c in row]
            if len(row) < 5:
                continue
            parts.append({"name": row[0], "type": row[1], "subtype": row[2],
                          "size": parse_size(row[4])})
    return parts


def parse_map(path: str):
    """Return {output_section: {object_path: bytes}} for the input sections."""
    out: dict[str, dict[str, int]] = defaultdict(lambda: defaultdict(int))
    section = None
    insec = ""
    in_memmap = False
    with open(path, errors="replace") as f:
        for line in f:
            if line.startswith("Linker script and memory map"):
                in_memmap = True
                continue
            if not in_memmap:
                continue
            if line and not line[0].isspace():
                m = SECTION_RE.match(line.rstrip("\n"))
                section = m.group(1) if m else None
                continue
            if section is None:
                continue
            mi = INSEC_RE.match(line.rstrip("\n"))
            if mi:
                insec = mi.group(1)
                continue
            m = INPUT_RE.match(line.rstrip("\n"))
            if not m:
                insec = ""
                continue
            name = (m.group(1) or "").strip() or insec
            insec = ""
            size = int(m.group(3), 16)
            obj = m.group(4).strip()
            if size == 0 or obj.startswith("*") or "=" in obj or "(size before" in obj:
                continue
            if ".str1." in name:
                obj = MERGED_STRINGS
            out[section][obj] += size
    return out


def find_nm() -> str | None:
    base = os.path.expanduser("~/.platformio/packages")
    for pkg in ("toolchain-xtensa-esp-elf", "toolchain-xtensa-esp32s3"):
        for name in ("xtensa-esp32s3-elf-nm", "xtensa-esp-elf-nm"):
            p = os.path.join(base, pkg, "bin", name)
            if os.path.exists(p):
                return p
    return None


def symbol_carveouts(elf: str) -> dict[tuple[str, str], int]:
    """Bytes per (category, from_category) for the SYMBOL_RULES symbols."""
    nm = find_nm()
    if not nm or not os.path.exists(elf):
        return {}
    out: dict[tuple[str, str], int] = defaultdict(int)
    txt = subprocess.run([nm, "-S", "-C", elf], capture_output=True, text=True).stdout
    for line in txt.splitlines():
        # "<addr> <size> <type> <demangled name, may contain spaces>"
        p = line.split(None, 3)
        if len(p) != 4:
            continue
        name = p[3].split("::")[-1]
        for cat, rx, src in SYMBOL_RULES:
            if re.match(rx, name):
                out[(cat, src)] += int(p[1], 16)
                break
    return out


def kb(n: int) -> str:
    return f"{n / 1024:,.0f}"


def pct(a: int, b: int) -> str:
    return f"{100.0 * a / b:.0f}%" if b else "-"


# The embedders (scripts/embed_lua_scripts.py, embed_docs) write one comment
# per module into the generated sources: "// $path.lua (N bytes, M deflated)".
# N is the stripped bytecode (or raw markdown), M what sits in flash.
MODULE_RE = re.compile(r"^// [$@](\S+) \((\d+) bytes, (\d+) deflated\)")
LUA_LIMIT_WARN = 700 * 1024   # Lua + docs; keep in step with scripts/embed_lua_scripts.py
LUA_LIMIT_FAIL = 768 * 1024


def fmt_delta(d: float, places: int = 0) -> str:
    """Signed KB delta; anything that rounds to zero prints as 0."""
    if round(d, places) == 0:
        return "0"
    return f"{d:+,.{places}f}"


def read_modules(path: str):
    mods = []
    if os.path.exists(path):
        for line in open(path):
            m = MODULE_RE.match(line)
            if m:
                mods.append((m.group(1), int(m.group(2)), int(m.group(3))))
    return mods


def read_folder_baseline(path: str):
    """Folder -> on-flash KB from the 'Embedded Lua by folder' table."""
    base, on, sub = {}, False, None
    if not path or not os.path.exists(path):
        return base
    for line in open(path):
        if line.startswith("## Embedded Lua by folder"):
            on = True
            continue
        if on and line.startswith("## "):
            break
        if not on:
            continue
        h = re.match(r"### `([^`]+)`", line)
        if h:
            sub = h.group(1)
            continue
        m = re.match(r"\| (?:&nbsp;)*`([^`]+)` \| \d+ \| [\d,]+ \| ([\d,]+) \|", line)
        if m:
            base[m.group(1)] = float(m.group(2).replace(",", ""))
            continue
        # Module rows: | `rel` | bytecode | flash | % | -> key "<folder><rel>"
        m = re.match(r"\| `([^`]+)` \| [\d,.]+ \| ([\d,.]+) \|", line)
        if m and sub:
            base[sub + m.group(1)] = float(m.group(2).replace(",", ""))
    return base


LUA_DETAIL = ("screens/", "services/")  # folders listed module by module


def lua_section(mods, docs, base, depth=2, top=10, detail=LUA_DETAIL):
    """Markdown lines: per-folder tree of embedded Lua plus the largest modules."""
    if not mods:
        return []
    agg = {}
    for path, byte, flash in mods:
        parts = path.split("/")[:-1]
        for i in range(0, min(len(parts), depth) + 1):
            key = "/".join(parts[:i]) + "/" if i else "lua/"
            a = agg.setdefault(key, [0, 0, 0])
            a[0] += 1; a[1] += byte; a[2] += flash
    total = agg["lua/"][2]
    has_base = bool(base)
    docs_total = sum(d[2] for d in docs)
    budget_used = total + docs_total
    state = ("over budget" if budget_used > LUA_LIMIT_FAIL else
             "over the warning" if budget_used > LUA_LIMIT_WARN else "within budget")
    L = ["## Embedded Lua by folder", "",
         f"{len(mods)} modules, {kb(total)} KB in flash ({kb(sum(m[1] for m in mods))} KB "
         f"of stripped bytecode, deflated), plus {kb(docs_total)} KB of embedded docs. "
         f"Together {kb(budget_used)} KB of the embedder's {kb(LUA_LIMIT_FAIL)} KB budget "
         f"(warning at {kb(LUA_LIMIT_WARN)} KB): {state}, {kb(LUA_LIMIT_FAIL - budget_used)} KB left.", "",
         "| Folder | Modules | Bytecode KB | Flash KB | % of Lua |" + (" Delta KB |" if has_base else ""),
         "|---|---:|---:|---:|---:|" + ("---:|" if has_base else "")]

    def walk(prefix, level):
        kids = [k for k in agg if k != prefix and k.startswith(prefix if prefix != "lua/" else "")
                and k.count("/") == level + 1 and k != "lua/"]
        for k in sorted(kids, key=lambda k: -agg[k][2]):
            n, b, f = agg[k]
            row = f"| `{k}` | {n} | {kb(b)} | {kb(f)} | {pct(f, total)} |"
            if has_base:
                old = base.get(k)
                row += f" {'new' if old is None else f'{f / 1024 - old:+,.0f}'} |"
            L.append(row.replace(f"| `{k}`", "| " + "&nbsp;&nbsp;" * level * 2 + f"`{k}`", 1)
                     if level else row)
            if level + 1 < depth:
                walk(k, level + 1)
    # Modules at the top level (boot.lua) form the "/" row.
    walk("lua/", 0)
    root_files = [m for m in mods if "/" not in m[0]]
    if root_files:
        f = sum(m[2] for m in root_files)
        L.append(f"| `(top level)` | {len(root_files)} | {kb(sum(m[1] for m in root_files))} | {kb(f)} | {pct(f, total)} |"
                 + (" |" if has_base else ""))
    L += ["", f"Largest modules (flash KB): " + ", ".join(
        f"`{p}` {kb(f)}" for p, _, f in sorted(mods, key=lambda m: -m[2])[:top]) + "."]
    # Per-module tables for the folders that dominate the budget.
    for folder in detail:
        rows = sorted((m for m in mods if m[0].startswith(folder)), key=lambda m: -m[2])
        if not rows:
            continue
        ftot = sum(m[2] for m in rows)
        L += ["", f"### `{folder}` ({len(rows)} modules, {kb(ftot)} KB in flash)", "",
              "| Module | Bytecode KB | Flash KB | % of folder |" + (" Delta KB |" if has_base else ""),
              "|---|---:|---:|---:|" + ("---:|" if has_base else "")]
        for path, byte, flash in rows:
            row = f"| `{path[len(folder):]}` | {byte / 1024:,.1f} | {flash / 1024:,.1f} | {pct(flash, ftot)} |"
            if has_base:
                old = base.get(path)
                row += f" {'new' if old is None else fmt_delta(flash / 1024 - old, 1)} |"
            L.append(row)
        if has_base:
            gone = sorted(k for k in base if k.startswith(folder) and not k.endswith("/")
                          and k not in {m[0] for m in rows})
            for k in gone:
                L.append(f"| ~~`{k[len(folder):]}`~~ | - | - | - | removed ({-base[k]:+,.1f}) |")
    if docs:
        L += ["", f"Embedded docs: {len(docs)} files, {kb(sum(d[2] for d in docs))} KB in flash "
              f"({kb(sum(d[1] for d in docs))} KB raw markdown), counted in the budget above."]
    L.append("")
    return L


def read_baseline(path: str):
    """Map 'Part' -> KB from the app table of an earlier report; the image
    total is stored under the key "_image"."""
    base = {}
    if not path or not os.path.exists(path):
        return base
    in_table = False
    for line in open(path):
        m = re.match(r"## What is in the app \(([\d,]+) KB", line)
        if m:
            base["_image"] = float(m.group(1).replace(",", ""))
        if line.startswith("## What is in the app"):
            in_table = True
            continue
        if in_table and line.startswith("## "):
            break
        if in_table and line.startswith("|") and not line.startswith("|--") and not line.startswith("| Part"):
            cells = [c.strip().strip("*") for c in line.strip().strip("|").split("|")]
            try:
                base[cells[0]] = float(cells[1].replace(",", ""))
            except (ValueError, IndexError):
                pass
    return base


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--env", default="t-deck-plus")
    ap.add_argument("--build-dir", default=None, help="default .pio/build/<env>")
    ap.add_argument("--partitions", default=os.path.join(ROOT, "partitions_16MB.csv"))
    ap.add_argument("--out", default=os.path.join(ROOT, "docs/size/flash-usage.md"))
    ap.add_argument("--baseline", default=None,
                    help="earlier report for a delta column (default: the --out file before overwriting)")
    ap.add_argument("--label", default=None, help="build label in the header (default: git describe)")
    ap.add_argument("--max-slot-pct", type=float, default=None,
                    help="exit 2 when the image fills more than this %% of the app slot (CI gate)")
    ap.add_argument("--warn-delta-kb", type=float, default=None,
                    help="print a GitHub ::warning when the image grew more than this vs the baseline")
    ap.add_argument("--history", default=None,
                    help="append one CSV row (date, sha, image, slot, free, per category) to this file")
    args = ap.parse_args()

    bdir = args.build_dir or os.path.join(ROOT, ".pio", "build", args.env)
    bin_path = os.path.join(bdir, "firmware.bin")
    # Arduino-only builds write firmware.map; IDF (CMake) builds name it
    # after the project (ezos.map).
    maps = [os.path.join(bdir, n) for n in ("firmware.map", "ezos.map")]
    maps += sorted(os.path.join(bdir, n) for n in os.listdir(bdir) if n.endswith(".map")) if os.path.isdir(bdir) else []
    map_path = next((p for p in maps if os.path.exists(p)), None)
    if not os.path.exists(bin_path) or not map_path:
        print(f"need {bin_path} and a .map file in {bdir}: run `pio run -e {args.env}` first",
              file=sys.stderr)
        return 1

    baseline_path = args.baseline or args.out
    baseline = read_baseline(baseline_path)

    parts = read_partitions(args.partitions)
    app_part = next((p for p in parts if p["type"] == "app"), None)
    app_slot = app_part["size"] if app_part else 0
    image = os.path.getsize(bin_path)

    sections = parse_map(map_path)
    per_cat: dict[str, int] = defaultdict(int)
    for sec, objs in sections.items():
        if sec in FLASH_SECTIONS or sec in INIT_SECTIONS:
            for obj, n in objs.items():
                per_cat[classify(obj)] += n
    for (cat, src), n in symbol_carveouts(os.path.join(bdir, "firmware.elf")).items():
        n = min(n, per_cat.get(src, 0))
        per_cat[src] -= n
        per_cat[cat] += n
    counted = sum(per_cat.values())
    # Image headers, padding and anything the map does not attribute.
    if image > counted:
        per_cat["Image headers and padding"] += image - counted

    def secsum(names):
        return sum(sum(sections[s].values()) for s in names if s in sections)

    dram_data = secsum((".dram0.data",))
    dram_bss = secsum((".dram0.bss",))
    iram = secsum(IRAM_SECTIONS)

    label = args.label
    if not label:
        try:
            label = subprocess.check_output(["git", "-C", ROOT, "describe", "--always", "--dirty"],
                                            text=True).strip()
        except Exception:
            label = "unknown"

    L = []
    L.append("# Flash and RAM usage")
    L.append("")
    L.append(f"Generated by `tools/size/size_report.py` for `{args.env}` at `{label}`. "
             "Static numbers from the partition table, `firmware.bin` and `firmware.map`; "
             "runtime heap and LittleFS contents need a device (Settings > Storage).")
    if len(baseline) > 1:
        L.append("")
        L.append(f"Delta column: compared with the previous version of this report.")
    L.append("")
    L.append("## Partitions (16 MB flash)")
    L.append("")
    L.append("| Partition | Type | Size (KB) | Used |")
    L.append("|---|---|---:|---|")
    for p in parts:
        used = "-"
        if p["type"] == "app":
            used = f"{pct(image, p['size'])} ({kb(image)} KB image)"
        L.append(f"| {p['name']} | {p['type']}/{p['subtype']} | {kb(p['size'])} | {used} |")
    L.append("")
    L.append(f"## What is in the app ({kb(image)} KB of a {kb(app_slot)} KB slot)")
    L.append("")
    has_base = len([k for k in baseline if not k.startswith("_")]) > 0
    hdr = "| Part | KB | % of image | % of slot |" + (" Delta KB |" if has_base else "")
    L.append(hdr)
    L.append("|---|---:|---:|---:|" + ("---:|" if has_base else ""))
    for name, n in sorted(per_cat.items(), key=lambda kv: -kv[1]):
        row = f"| {name} | {kb(n)} | {pct(n, image)} | {pct(n, app_slot)} |"
        if has_base:
            old = baseline.get(name)
            d = (n / 1024 - old) if old is not None else None
            row += f" {'new' if d is None else f'{d:+,.0f}'} |"
        L.append(row)
    free = app_slot - image
    row = f"| **Free in the slot** | **{kb(free)}** | - | **{pct(free, app_slot)}** |"
    if has_base:
        old = baseline.get("Free in the slot")
        row += f" {'' if old is None else f'{free / 1024 - old:+,.0f}'} |"
    L.append(row)
    L.append("")
    L += lua_section(read_modules("src/lua/embedded_lua_scripts.cpp"),
                     read_modules("src/lua/embedded_docs.cpp"),
                     read_folder_baseline(args.baseline))
    L.append("## Static RAM (fixed at build time)")
    L.append("")
    L.append("| Region | KB |")
    L.append("|---|---:|")
    L.append(f"| DRAM .data | {kb(dram_data)} |")
    L.append(f"| DRAM .bss | {kb(dram_bss)} |")
    L.append(f"| IRAM (code and data in internal RAM) | {kb(iram)} |")
    L.append("")
    L.append("Categories come from the object path in the linker map (rules in "
             "`CATEGORIES` in the script). The linker merges identical string "
             "constants into the first object that uses them, so a single object "
             "can look bigger than its own code.")
    L.append("")

    os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
    with open(args.out, "w") as f:
        f.write("\n".join(L))
    print(f"wrote {args.out}: image {kb(image)} KB = {pct(image, app_slot)} of the app slot")

    if args.history:
        cats = [c for c, _ in CATEGORIES] + [OTHER, MERGED_STRINGS]
        new = not os.path.exists(args.history) or os.path.getsize(args.history) == 0
        with open(args.history, "a", newline="") as f:
            w = csv.writer(f)
            if new:
                w.writerow(["date", "sha", "image_bytes", "slot_bytes", "slot_pct", "free_bytes"] + cats)
            sha = os.environ.get("GITHUB_SHA") or label
            date = subprocess.run(["date", "-u", "+%Y-%m-%dT%H:%M:%SZ"], capture_output=True,
                                  text=True).stdout.strip()
            w.writerow([date, sha[:12], image, app_slot, f"{100.0 * image / app_slot:.1f}",
                        app_slot - image] + [per_cat.get(c, 0) for c in cats])
        print(f"appended a row to {args.history}")

    rc = 0
    if args.warn_delta_kb is not None and "_image" in baseline:
        grew = image / 1024 - baseline["_image"]
        if grew > args.warn_delta_kb:
            print(f"::warning title=Firmware size::image grew {grew:,.0f} KB "
                  f"(threshold {args.warn_delta_kb:,.0f} KB); see the size report")
    if args.max_slot_pct is not None and app_slot and 100.0 * image / app_slot > args.max_slot_pct:
        print(f"::error title=Firmware size::image is {100.0 * image / app_slot:.1f}% of the app slot "
              f"(limit {args.max_slot_pct:.0f}%)")
        rc = 2
    return rc


if __name__ == "__main__":
    sys.exit(main())
