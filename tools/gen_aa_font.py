#!/usr/bin/env python3
"""
Pre-rasterise a TTF into an anti-aliased bitmap font for ezOS.

Each glyph is stored as an 8-bit alpha mask; the on-device renderer blends
these against the framebuffer to get smooth edges without a TTF engine.

Output: one C++ header per (font, size) combination under `src/fonts/`.

Usage:
    python tools/gen_aa_font.py
"""

from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont


# -----------------------------------------------------------------------------
# Build configuration
# -----------------------------------------------------------------------------

@dataclass
class FontSpec:
    ttf:       Path        # TTF/TTC file to rasterise
    size_px:   int         # pixel size (roughly matches lgfx FreeMono sizes)
    weight:    int         # variable-font weight axis (400 = regular)
    out_name:  str         # C++ namespace / generated header stem


REPO_ROOT = Path(__file__).resolve().parent.parent
# Atkinson Hyperlegible (Braille Institute, OFL). Picked over Inter for the
# AA UI fonts because its glyphs are designed for maximum distinctiveness
# at low PPEM — side-bearings don't rely on sub-pixel detail, so letters
# in a word read as evenly spaced even at 9-11 px. Inter's tighter UI
# metrics degrade into visible "clumps" around glyphs with a +1 px left
# bearing (e.g. k/p in "Desktop"). We keep the `InterAA*` namespaces so
# the C++ side doesn't need plumbing changes.
ATK_DIR  = REPO_ROOT / "tools" / "fonts"
ATK_REG  = ATK_DIR / "AtkinsonHyperlegible-Regular.ttf"
ATK_BOLD = ATK_DIR / "AtkinsonHyperlegible-Bold.ttf"
ATK_ITAL = ATK_DIR / "AtkinsonHyperlegible-Italic.ttf"
ATK_BI   = ATK_DIR / "AtkinsonHyperlegible-BoldItalic.ttf"

# Sizes x styles. The namespaces (`InterAA9`, `InterAA9Bold`,
# `InterAA9Italic`, `InterAA9BoldItalic`, ...) mirror the 2-D [size][style]
# lookup table on the C++ side (see display.cpp).
#
# 15 px and 21 px were added for a future text-size setting. They ship in
# regular and bold only: italics at those sizes would add roughly another
# 110 KB of flash for a style no screen asks for at those sizes yet. Add a
# size to ITALIC_SIZES to generate its italic and bold-italic faces too
# (and fill in the matching AA_FONTS slots in display.cpp).
SIZES        = [9, 11, 13, 15, 17, 21]
ITALIC_SIZES = [9, 11, 13, 17]

FONTS = []
for _size in SIZES:
    FONTS.append(FontSpec(ATK_REG,  _size, 400, f"InterAA{_size}"))
    FONTS.append(FontSpec(ATK_BOLD, _size, 700, f"InterAA{_size}Bold"))
    if _size in ITALIC_SIZES:
        FONTS.append(FontSpec(ATK_ITAL, _size, 400, f"InterAA{_size}Italic"))
        FONTS.append(FontSpec(ATK_BI,   _size, 700, f"InterAA{_size}BoldItalic"))

# Character coverage. Keep in sync with src/util/font_charset.h and
# lua/util/charset.lua; tools/tests/test_font_charset.cpp checks the C++
# side against the generated tables.
#
# ASCII is stored as a dense run so the renderer can index it directly. Every
# other covered codepoint goes in a sorted side table (`ext_cp`) that the
# renderer binary-searches. Glyph order in the output: ASCII, then the
# extras in ascending codepoint order.
FIRST_CHAR = 0x20    # space
LAST_CHAR  = 0x7E    # tilde

LATIN1_FIRST = 0xA0
LATIN1_LAST  = 0xFF
LATIN1_SKIP  = {0xAD}   # soft hyphen: invisible, never drawn
EXTRA_CODEPOINTS = [
    0x2013, 0x2014,                  # en dash, em dash
    0x2018, 0x2019, 0x201C, 0x201D,  # curly single / double quotes
    0x2022, 0x2026,                  # bullet, ellipsis
    0x20AC,                          # euro sign
    0x2190, 0x2191, 0x2192, 0x2193,  # left, up, right, down arrows
]
# U+00B7 (middle dot) is already part of the Latin-1 block.

EXT_CODEPOINTS = sorted(
    {c for c in range(LATIN1_FIRST, LATIN1_LAST + 1) if c not in LATIN1_SKIP}
    | set(EXTRA_CODEPOINTS)
)
ALL_CODEPOINTS = list(range(FIRST_CHAR, LAST_CHAR + 1)) + EXT_CODEPOINTS

# Atkinson Hyperlegible has no arrow glyphs, so those four are drawn
# procedurally with a stroke weight matched to the face.
ARROWS = {0x2190: "left", 0x2191: "up", 0x2192: "right", 0x2193: "down"}


# -----------------------------------------------------------------------------
# Glyph extraction
# -----------------------------------------------------------------------------

@dataclass
class Glyph:
    char:       int
    width:      int
    height:     int
    x_offset:   int   # pixels to add to cursor x before drawing
    y_offset:   int   # pixels from the top of the text row
    x_advance:  int   # Q8.8 fixed-point advance (pixels * 256). Storing
                      # subpixel precision lets the renderer accumulate a
                      # fractional pen position across a string instead of
                      # rounding each character in isolation — crucial for
                      # even inter-letter spacing at small sizes.
    data_offset: int


def draw_arrow(kind: str, spec: FontSpec, canvas: tuple[int, int],
               ascent: int) -> tuple[Image.Image, int]:
    """Draw an arrow glyph on a `canvas`-sized mask with the baseline at
    y = ascent. Returns (mask, advance_q8). Supersampled 8x so the strokes
    anti-alias like the font's own glyphs; italic faces are sheared."""
    ss = 8
    size = spec.size_px
    cw, ch = canvas
    img = Image.new("L", (cw * ss, ch * ss), 0)
    d = ImageDraw.Draw(img)
    stroke = max(1.0, size * (0.14 if spec.weight >= 600 else 0.09)) * ss
    adv = size * 0.95
    mid = ascent - size * 0.30          # arrow axis: about mid x-height
    head = size * 0.22                  # arrowhead leg length
    x0 = size * 0.08
    x1 = adv - size * 0.08
    if kind in ("left", "right"):
        tip, tail = (x0, x1) if kind == "left" else (x1, x0)
        sgn = 1 if kind == "left" else -1
        d.line([(tail * ss, mid * ss), (tip * ss, mid * ss)],
               fill=255, width=round(stroke))
        for dy in (-head, head):
            d.line([(tip * ss, mid * ss),
                    ((tip + sgn * head) * ss, (mid + dy) * ss)],
                   fill=255, width=round(stroke))
    else:
        cx = adv / 2
        top = ascent - size * 0.72
        bot = ascent
        tip, tail = (top, bot) if kind == "up" else (bot, top)
        sgn = 1 if kind == "up" else -1
        d.line([(cx * ss, tail * ss), (cx * ss, tip * ss)],
               fill=255, width=round(stroke))
        for dx in (-head, head):
            d.line([(cx * ss, tip * ss),
                    ((cx + dx) * ss, (tip + sgn * head) * ss)],
                   fill=255, width=round(stroke))
    if spec.ttf in (ATK_ITAL, ATK_BI):
        shear = 0.2   # ~11 degrees, close to the face's own slant
        # Output x = input x + shear * (y - baseline): shears about baseline.
        img = img.transform(img.size, Image.AFFINE,
                            (1, shear, -shear * ascent * ss, 0, 1, 0),
                            resample=Image.BICUBIC)
    return img.resize((cw, ch), Image.BOX), round(adv * 256)


def rasterise(spec: FontSpec) -> tuple[list[Glyph], bytes, int, int]:
    font = ImageFont.truetype(str(spec.ttf), spec.size_px)
    # Variable-font axis for Inter: "wght" controls weight.
    try:
        font.set_variation_by_axes([spec.weight])
    except Exception:
        pass

    ascent, descent = font.getmetrics()
    y_advance = ascent + descent

    # Generous canvas — big enough for descenders and any side bearings.
    canvas_w = spec.size_px * 3
    canvas_h = y_advance + spec.size_px

    alpha = bytearray()
    glyphs: list[Glyph] = []

    for code in ALL_CODEPOINTS:
        ch = chr(code)

        # Render the glyph on a blank canvas with the baseline pinned at
        # y = ascent (anchor "ls" = left, baseline). That way cropping the
        # bbox yields a y_offset measured from the row top: capital letters
        # get yo ≈ 0, x-height glyphs yo ≈ ascent - x_height, descenders
        # stretch below ascent.
        if code in ARROWS:
            img, x_advance = draw_arrow(
                ARROWS[code], spec, (canvas_w, canvas_h), ascent)
        else:
            img = Image.new("L", (canvas_w, canvas_h), 0)
            ImageDraw.Draw(img).text(
                (0, ascent), ch, fill=255, anchor="ls", font=font,
            )
            x_advance = round(font.getlength(ch) * 256)

        bbox = img.getbbox()
        # Store the subpixel advance as Q8.8 so the renderer can keep a
        # fractional pen position across a string. This avoids the
        # per-character rounding bias (ceil lost even spacing; round
        # risks touching glyphs) and reproduces the font's designed
        # metrics to within 1/256 px.

        if bbox is None:
            # Space-like glyph: only an advance, no pixels.
            glyphs.append(Glyph(
                char=code, width=0, height=0,
                x_offset=0, y_offset=0,
                x_advance=x_advance,
                data_offset=len(alpha),
            ))
            continue

        cropped = img.crop(bbox)
        w, h = cropped.size
        xo, yo = bbox[0], bbox[1]

        # tobytes() on a real Image returns unpadded row-major bytes.
        pixels = cropped.tobytes()
        data_offset = len(alpha)
        alpha.extend(pixels)

        glyphs.append(Glyph(
            char=code,
            width=w,
            height=h,
            x_offset=xo,
            y_offset=yo,
            x_advance=x_advance,
            data_offset=data_offset,
        ))

    # The on-device Glyph packs the alpha offset into 16 bits and the
    # bearings into signed bytes; fail loudly instead of wrapping.
    if len(alpha) > 0xFFFF:
        raise SystemExit(f"{spec.out_name}: alpha data {len(alpha)} B exceeds "
                         "the 16-bit glyph offset")
    for g in glyphs:
        if not (-128 <= g.x_offset <= 127 and -128 <= g.y_offset <= 127):
            raise SystemExit(f"{spec.out_name}: U+{g.char:04X} bearing overflow")
        if g.x_advance > 0xFFFF or g.width > 255 or g.height > 255:
            raise SystemExit(f"{spec.out_name}: U+{g.char:04X} metric overflow")
    return glyphs, bytes(alpha), ascent, y_advance


# -----------------------------------------------------------------------------
# Header emission
# -----------------------------------------------------------------------------

HEADER_TEMPLATE = """\
#pragma once

#include <cstdint>

// Auto-generated anti-aliased bitmap font.
// Source: {src}
// Size:   {size}px, weight {weight}
// Range:  0x{first:02X}..0x{last:02X} + {ext_count} extra codepoints (Latin-1, punctuation, arrows, euro)
//
// Do not edit by hand — regenerate with `python tools/gen_aa_font.py`.

namespace {ns} {{

static const uint8_t alpha_data[] = {{
{alpha_rows}
}};

struct __attribute__((packed)) Glyph {{
    uint8_t  w;
    uint8_t  h;
    int8_t   xo;
    int8_t   yo;
    uint16_t adv;   // Q8.8 pixels (pixels * 256)
    uint16_t off;
}};

// Glyph order: the dense ASCII run first (index = codepoint - first_char),
// then the extras in the same order as `ext_cp`.
static const Glyph glyphs[] = {{
{glyph_rows}
}};

// Sorted codepoints of the extra glyphs; glyph index is
// (last_char - first_char + 1) + position in this array.
static const uint16_t ext_cp[] = {{
{ext_rows}
}};
constexpr uint16_t ext_count  = {ext_count};

constexpr uint8_t  first_char = 0x{first:02X};
constexpr uint8_t  last_char  = 0x{last:02X};
constexpr uint8_t  ascent     = {ascent};
constexpr uint8_t  y_advance  = {y_adv};

}}  // namespace {ns}
"""


def format_alpha(alpha: bytes, indent: str = "    ", width: int = 16) -> str:
    lines = []
    for i in range(0, len(alpha), width):
        row = ", ".join(f"0x{b:02x}" for b in alpha[i:i + width])
        lines.append(f"{indent}{row},")
    return "\n".join(lines)


def format_glyphs(glyphs: list[Glyph]) -> str:
    lines = []
    for g in glyphs:
        disp = chr(g.char) if 0x20 < g.char < 0x7F else f"U+{g.char:04X}"
        if g.char == ord("'") or g.char == ord("\\"):
            disp = "?"
        lines.append(
            f"    {{ {g.width:3d}, {g.height:3d}, {g.x_offset:3d}, "
            f"{g.y_offset:3d}, {g.x_advance:5d}, {g.data_offset:5d} }},"
            f"  // '{disp}'"
        )
    return "\n".join(lines)


def format_ext(indent: str = "    ", width: int = 12) -> str:
    lines = []
    for i in range(0, len(EXT_CODEPOINTS), width):
        row = ", ".join(f"0x{c:04X}" for c in EXT_CODEPOINTS[i:i + width])
        lines.append(f"{indent}{row},")
    return "\n".join(lines)


def emit(spec: FontSpec, glyphs: list[Glyph], alpha: bytes,
         ascent: int, y_adv: int) -> None:
    out = REPO_ROOT / "src" / "fonts" / f"{spec.out_name}.h"
    content = HEADER_TEMPLATE.format(
        src=spec.ttf.name,
        size=spec.size_px,
        weight=spec.weight,
        first=FIRST_CHAR,
        last=LAST_CHAR,
        ns=spec.out_name,
        alpha_rows=format_alpha(alpha),
        glyph_rows=format_glyphs(glyphs),
        ext_rows=format_ext(),
        ext_count=len(EXT_CODEPOINTS),
        ascent=ascent,
        y_adv=y_adv,
    )
    out.write_text(content)
    print(f"  {spec.out_name}: {len(alpha):5d}B alpha, {len(glyphs)} glyphs -> {out}")


def main() -> None:
    missing = [s.ttf for s in FONTS if not s.ttf.exists()]
    if missing:
        names = ", ".join(str(p) for p in sorted(set(missing)))
        raise SystemExit(f"Source TTF(s) not found: {names}")
    print("Rasterising AA fonts")
    for spec in FONTS:
        glyphs, alpha, ascent, y_adv = rasterise(spec)
        emit(spec, glyphs, alpha, ascent, y_adv)
    print("Done.")


if __name__ == "__main__":
    main()
