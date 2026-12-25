#!/usr/bin/env python3
"""
Generate the on-device emoji glyph tables (src/fonts/emoji_glyphs.cpp).

Every emoji is a 1-bit square bitmap in two size classes: 12 px (drawn
next to the 10/12/13 px word and mono fonts) and 16 px (Large text). The
24 px rung (Extra large) draws the 12 px glyph at 2x, so it needs no
table of its own.

Sources, all SIL Open Font License 1.1 (see src/fonts/LICENSES/):

  * 16 px: GNU Unifont 18.0.02 (plane 0 + "Unifont Upper" plane 1 .hex
    files). Unifont is pixel-native at 16x16 and dual-licensed OFL-1.1 /
    GPL-2+ with the font embedding exception since 13.0.04; we use it
    under the OFL.
  * 12 px: Noto Emoji (monochrome, variable weight) from google/fonts,
    rasterised at 11 px / weight 600 with a fixed threshold. Where Noto
    lacks a glyph, the Unifont 16 px glyph is box-downsampled instead.
  * The emoji list and picker order come from Unicode emoji-test.txt
    (17.0): every fully-qualified single-codepoint emoji (optionally with
    U+FE0F) at or above U+2000. Lower codepoints (copyright, registered)
    stay with the text fonts.
  * tools/icons/emoji_overrides.txt: hand-drawn glyphs that replace the
    generated ones for the most used emoji, plus the `placeholder` glyph
    (unknown emoji) and `flag` glyph (any regional-indicator pair).

Downloads go to the git-ignored tools/fonts/emoji/ and are checked
against the SHA-256 values below:

    python tools/gen_emoji.py --download    # fetch sources once
    python tools/gen_emoji.py               # regenerate the table
    python tools/gen_emoji.py --preview 1F600,1F44D   # ASCII preview

Storage: a sorted uint16 key per emoji (codepoint, or codepoint - 0x10000
for plane 1, which cannot collide because no BMP emoji sits at or above
U+F000), then fixed-size bitstreams: 18 bytes per 12 px glyph (144 bits)
and 32 bytes per 16 px glyph. Glyph i lives at offset i * size, so no
offset table is needed.
"""

import argparse
import gzip
import hashlib
import sys
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
FONT_DIR = ROOT / "tools" / "fonts" / "emoji"
OVERRIDES = ROOT / "tools" / "icons" / "emoji_overrides.txt"
OUT = ROOT / "src" / "fonts" / "emoji_glyphs.cpp"

NOTO_COMMIT = "8b0a1d0f5983c89bc2b93f1b5fb55f9e252744b5"
SOURCES = {
    "unifont-18.0.02.hex.gz": (
        "https://unifoundry.com/pub/unifont/unifont-18.0.02/font-builds/unifont-18.0.02.hex.gz",
        "d3ce17bd594725ae99c2b15b964852d3c697f041c24cb977ea263dbef8363b7c"),
    "unifont_upper-18.0.02.hex.gz": (
        "https://unifoundry.com/pub/unifont/unifont-18.0.02/font-builds/unifont_upper-18.0.02.hex.gz",
        "04b829ca80ab5cd95aa978117874baa4c74c317ead7baddf29264e8108832190"),
    "NotoEmoji-wght.ttf": (
        f"https://github.com/google/fonts/raw/{NOTO_COMMIT}/ofl/notoemoji/NotoEmoji%5Bwght%5D.ttf",
        "de6c18832938afc99caf132b39d6a30a19bac7f2e812e28db2535b4608d27551"),
    "emoji-test-17.0.txt": (
        "https://www.unicode.org/Public/17.0.0/emoji/emoji-test.txt",
        "1d8a944f88d7952f7ef7c5167fef3c67995bcae24543949710231b03a201acda"),
}

# Picker tabs: emoji-test group name -> short label drawn on the device.
GROUPS = [
    ("Smileys & Emotion", "Faces"),
    ("People & Body", "People"),
    ("Animals & Nature", "Nature"),
    ("Food & Drink", "Food"),
    ("Travel & Places", "Places"),
    ("Activities", "Fun"),
    ("Objects", "Objects"),
    ("Symbols", "Symbols"),
    ("Flags", "Flags"),
]

NOTO_SIZE, NOTO_WEIGHT, NOTO_THRESHOLD = 11, 600, 100


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def download():
    FONT_DIR.mkdir(parents=True, exist_ok=True)
    for name, (url, digest) in SOURCES.items():
        dst = FONT_DIR / name
        if not dst.exists():
            print(f"fetch {url}")
            req = urllib.request.Request(url, headers={"User-Agent": "gen_emoji"})
            with urllib.request.urlopen(req) as r:
                dst.write_bytes(r.read())
        if sha256(dst) != digest:
            sys.exit(f"{dst}: sha256 mismatch (expected {digest})")


def check_sources():
    for name, (url, digest) in SOURCES.items():
        p = FONT_DIR / name
        if not p.exists():
            sys.exit(f"missing {p}; run: python tools/gen_emoji.py --download\n  ({url})")
        if sha256(p) != digest:
            sys.exit(f"{p}: sha256 mismatch, re-download with --download")


def parse_emoji_test():
    """Return [(group_label, cp)] in CLDR order for single-codepoint emoji."""
    out, group = [], None
    labels = dict(GROUPS)
    for line in (FONT_DIR / "emoji-test-17.0.txt").read_text(encoding="utf-8").splitlines():
        if line.startswith("# group:"):
            group = labels.get(line.split(":", 1)[1].strip())
            continue
        if not line or line.startswith("#") or group is None:
            continue
        fields, _, _ = line.partition("#")
        cps, status = (s.strip() for s in fields.split(";"))
        if status != "fully-qualified":
            continue
        cps = [int(c, 16) for c in cps.split()]
        if len(cps) == 2 and cps[1] == 0xFE0F:
            cps = cps[:1]
        if len(cps) != 1 or cps[0] < 0x2000:
            continue
        out.append((group, cps[0]))
    return out


def load_unifont():
    glyphs = {}
    for name in ("unifont-18.0.02.hex.gz", "unifont_upper-18.0.02.hex.gz"):
        with gzip.open(FONT_DIR / name, "rt") as f:
            for line in f:
                cp, _, hx = line.strip().partition(":")
                if len(hx) == 64:  # 16x16 cells only; 8x16 cells are text glyphs
                    glyphs[int(cp, 16)] = hx
    return glyphs


def unifont_bitmap(hx):
    return [[(int(hx[y * 4:y * 4 + 4], 16) >> (15 - x)) & 1 for x in range(16)] for y in range(16)]


def downsample(bm, src, dst):
    """Box-filter a src x src bitmap to dst x dst; on when >= 40 % ink."""
    out = []
    for y in range(dst):
        row = []
        for x in range(dst):
            y0, y1 = y * src / dst, (y + 1) * src / dst
            x0, x1 = x * src / dst, (x + 1) * src / dst
            ink = area = 0.0
            for sy in range(int(y0), min(src, int(y1 + 0.999))):
                for sx in range(int(x0), min(src, int(x1 + 0.999))):
                    a = (min(y1, sy + 1) - max(y0, sy)) * (min(x1, sx + 1) - max(x0, sx))
                    area += a
                    ink += a * bm[sy][sx]
            row.append(1 if area and ink / area >= 0.4 else 0)
        out.append(row)
    return out


class Noto:
    def __init__(self):
        from PIL import ImageFont
        self.font = ImageFont.truetype(str(FONT_DIR / "NotoEmoji-wght.ttf"), NOTO_SIZE)
        self.font.set_variation_by_axes([NOTO_WEIGHT])
        self.notdef = self._raw(0x10FFFD)

    def _raw(self, cp):
        from PIL import Image, ImageDraw
        im = Image.new("L", (48, 48), 0)
        ImageDraw.Draw(im).text((24, 24), chr(cp), font=self.font, fill=255, anchor="mm")
        return im

    def bitmap(self, cp, size=12):
        im = self._raw(cp)
        if im.tobytes() == self.notdef.tobytes():
            return None
        bb = im.getbbox()
        if not bb:
            return None
        cx, cy = (bb[0] + bb[2]) // 2, (bb[1] + bb[3]) // 2
        x0, y0 = cx - size // 2, cy - size // 2
        return [[1 if im.getpixel((x0 + x, y0 + y)) > NOTO_THRESHOLD else 0
                 for x in range(size)] for y in range(size)]


def parse_overrides():
    """{(key, size): bitmap}; key is an int codepoint or 'placeholder' / 'flag'.

    Lines starting with ';' are comments ('#' is the ink character).
    """
    out, lines = {}, OVERRIDES.read_text(encoding="utf-8").splitlines()
    i = 0
    while i < len(lines):
        line = lines[i].strip()
        if not line or line.startswith(";"):
            i += 1
            continue
        parts = line.split()
        if len(parts) < 2 or not parts[1].isdigit():
            sys.exit(f"{OVERRIDES}:{i + 1}: expected '<U+XXXX|name> <size>'")
        key = int(parts[0][2:], 16) if parts[0].upper().startswith("U+") else parts[0]
        size = int(parts[1])
        rows = [r.strip() for r in lines[i + 1:i + 1 + size]]
        if len(rows) != size or any(len(r) != size or set(r) - {".", "#"} for r in rows):
            sys.exit(f"{OVERRIDES}:{i + 1}: {parts[0]} needs {size} rows of {size} '.'/'#'")
        if (key, size) in out:
            sys.exit(f"{OVERRIDES}:{i + 1}: duplicate {parts[0]} {size}")
        out[(key, size)] = [[1 if c == "#" else 0 for c in r] for r in rows]
        i += 1 + size
    return out


def pack(bm):
    bits = [v for row in bm for v in row]
    bits += [0] * (-len(bits) % 8)
    return bytes(int("".join(map(str, bits[i:i + 8])), 2) for i in range(0, len(bits), 8))


def fold(cp):
    return cp - 0x10000 if cp >= 0x10000 else cp


def build():
    check_sources()
    order = parse_emoji_test()
    uni = load_unifont()
    noto = Noto()
    over = parse_overrides()
    glyphs = {}  # cp -> (bm12, bm16)
    stats = {"override12": 0, "override16": 0, "noto12": 0, "down12": 0, "uni16": 0, "noto16": 0, "missing": []}
    for _, cp in order:
        if cp in glyphs:
            continue
        b16 = over.get((cp, 16))
        if b16:
            stats["override16"] += 1
        elif cp in uni:
            b16 = unifont_bitmap(uni[cp]); stats["uni16"] += 1
        else:
            b16 = noto.bitmap(cp, 16)
            if b16:
                stats["noto16"] += 1
        b12 = over.get((cp, 12))
        if b12:
            stats["override12"] += 1
        else:
            b12 = noto.bitmap(cp, 12)
            if b12:
                stats["noto12"] += 1
            elif b16:
                b12 = downsample(b16, 16, 12); stats["down12"] += 1
        if not b12 or not b16:
            stats["missing"].append(cp)
            continue
        glyphs[cp] = (b12, b16)
    for k in ("placeholder", "flag"):
        for s in (12, 16):
            if (k, s) not in over:
                sys.exit(f"{OVERRIDES}: missing required '{k} {s}' glyph")
    unused = [k for k in over if isinstance(k[0], int) and k[0] not in glyphs]
    if unused:
        sys.exit(f"{OVERRIDES}: overrides for codepoints not in the emoji set: "
                 + ", ".join(f"U+{k[0]:04X}" for k in unused))

    cps = sorted(glyphs, key=fold)
    index = {cp: i for i, cp in enumerate(cps)}
    picker = []
    for _, label in GROUPS:
        members = []
        for g, cp in order:
            if g == label and cp in index and index[cp] not in members:
                members.append(index[cp])
        picker.append((label, members))
    write(cps, glyphs, over, picker, stats)


def c_bytes(data, indent="    "):
    out = []
    for i in range(0, len(data), 18):
        out.append(indent + ", ".join(f"0x{b:02X}" for b in data[i:i + 18]) + ",")
    return "\n".join(out)


def write(cps, glyphs, over, picker, stats):
    n = len(cps)
    keys = ",\n".join("    " + ", ".join(f"0x{fold(c):04X}" for c in cps[i:i + 12]) for i in range(0, n, 12))
    g12 = b"".join(pack(glyphs[c][0]) for c in cps)
    g16 = b"".join(pack(glyphs[c][1]) for c in cps)
    porder = [i for _, m in picker for i in m]
    ranges, start = [], 0
    for label, m in picker:
        ranges.append((label, start, len(m)))
        start += len(m)
    flash = n * 2 + len(g12) + len(g16) + len(porder) * 2 + 4 * (18 + 32)
    src = f"""// Generated by tools/gen_emoji.py -- do not edit. Regenerate with:
//   python tools/gen_emoji.py
// {n} emoji. 16 px: GNU Unifont 18.0.02 ({stats['uni16']}), Noto Emoji ({stats['noto16']}),
// hand-drawn ({stats['override16']}). 12 px: Noto Emoji ({stats['noto12']}), Unifont
// downsampled ({stats['down12']}), hand-drawn ({stats['override12']}) from
// tools/icons/emoji_overrides.txt. Fonts: SIL OFL 1.1, see src/fonts/LICENSES/.
// Table size: {flash} bytes.

#include "emoji_glyphs.h"

namespace emoji_glyphs {{

const uint16_t kCount = {n};

const uint16_t kKeys[{n}] = {{
{keys}
}};

const uint8_t kGlyph12[{len(g12)}] = {{
{c_bytes(g12)}
}};

const uint8_t kGlyph16[{len(g16)}] = {{
{c_bytes(g16)}
}};

const uint8_t kPlaceholder12[kBytes12] = {{
{c_bytes(pack(over[('placeholder', 12)]))}
}};
const uint8_t kPlaceholder16[kBytes16] = {{
{c_bytes(pack(over[('placeholder', 16)]))}
}};
const uint8_t kFlag12[kBytes12] = {{
{c_bytes(pack(over[('flag', 12)]))}
}};
const uint8_t kFlag16[kBytes16] = {{
{c_bytes(pack(over[('flag', 16)]))}
}};

// Picker order (CLDR, from emoji-test.txt) as indices into kKeys.
const uint16_t kPickerOrder[{len(porder)}] = {{
{chr(10).join("    " + ", ".join(str(v) for v in porder[i:i + 16]) + "," for i in range(0, len(porder), 16))}
}};

const PickerGroup kPickerGroups[{len(ranges)}] = {{
{chr(10).join(f'    {{ "{l}", {s}, {c} }},' for l, s, c in ranges)}
}};
const uint8_t kPickerGroupCount = {len(ranges)};

}}  // namespace emoji_glyphs
"""
    OUT.write_text(src)
    print(f"wrote {OUT.relative_to(ROOT)}: {n} emoji, {flash} bytes of tables")
    print("  " + ", ".join(f"{k}={v}" for k, v in stats.items() if k != "missing"))
    if stats["missing"]:
        print("  no glyph in any source (drawn as placeholder): "
              + " ".join(f"U+{c:04X}" for c in stats["missing"]))


def preview(cps):
    check_sources()
    uni, noto, over = load_unifont(), Noto(), parse_overrides()
    for cp in cps:
        b12 = over.get((cp, 12)) or noto.bitmap(cp, 12) or [[0] * 12] * 12
        b16 = over.get((cp, 16)) or (unifont_bitmap(uni[cp]) if cp in uni else [[0] * 16] * 16)
        print(f"U+{cp:04X}")
        for y in range(16):
            a = "".join("#" if v else "." for v in b12[y]) if y < 12 else " " * 12
            print(a, "  ", "".join("#" if v else "." for v in b16[y]))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--download", action="store_true", help="fetch missing sources into tools/fonts/emoji/")
    ap.add_argument("--preview", help="comma-separated hex codepoints to print as ASCII art")
    a = ap.parse_args()
    if a.download:
        download()
    if a.preview:
        preview([int(c, 16) for c in a.preview.split(",")])
    elif not a.download or OVERRIDES.exists():
        build()


if __name__ == "__main__":
    main()
