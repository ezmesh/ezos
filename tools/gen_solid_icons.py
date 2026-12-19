#!/usr/bin/env python3
"""
Rasterise the solid 16-unit icon set of the ezOS design proposal into
4-bit alpha maps for the Lua UI (lua/ezui/solid_icons.lua).

Each icon is an SVG fragment on a 16x16 viewBox, copied from the design
board "Icons: outline vs solid". Dock tiles draw the "*20" variants at
20 px; list rows draw the plain names at 16 px. Every cut-out in the
shapes is at least 2 device pixels wide, so they survive rasterisation.

Output stores one hex digit (alpha 0..15) per pixel, row-major, so the
Lua side can blend a glyph onto any known background colour once and
cache the result as a sprite (see ezui/dl.lua).

Usage:
    pip install cairosvg pillow
    python tools/gen_solid_icons.py
"""

import io
import re
from pathlib import Path

import cairosvg
from PIL import Image

REPO_ROOT = Path(__file__).resolve().parent.parent
OUT = REPO_ROOT / "lua" / "ezui" / "solid_icons.lua"

# name -> SVG inner markup (fill/stroke use currentColor)
ICONS = {
    "messages20": (
        '<path fill-rule="evenodd" d="M1.5 2.5h13v9h-6.5l-4 3.2v-3.2h-2.5zM4.5 5v1.7h7V5zM4.5 8v1.7h4.5V8z"/>'
    ),
    "contacts20": (
        '<mask id="pm"><rect width="16" height="16" fill="#fff"/><circle cx="6" cy="5.5" r="2.9" fill="#000" stroke="#000" stroke-width="1.6"/><path d="M0.6 14.5c0-3.3 2.3-5 5.4-5s5.4 1.7 5.4 5z" fill="#000" stroke="#000" stroke-width="1.6"/></mask><g mask="url(#pm)"><circle cx="11.3" cy="4.6" r="2.4"/><path d="M8 14.5c.3-3.4 1.6-5 4-5s3.5 1.6 3.5 5z"/></g><circle cx="6" cy="5.5" r="2.9"/><path d="M0.6 14.5c0-3.3 2.3-5 5.4-5s5.4 1.7 5.4 5z"/>'
    ),
    "pin20": (
        '<path fill-rule="evenodd" d="M8 15.2s5.2-4.7 5.2-8.7a5.2 5.2 0 0 0-10.4 0c0 4 5.2 8.7 5.2 8.7zM8 4.6a1.9 1.9 0 1 0 0 3.8a1.9 1.9 0 1 0 0-3.8z"/>'
    ),
    "grid": (
        '<rect x="1.5" y="1.5" width="5.5" height="5.5" rx="1.2"/><rect x="9" y="1.5" width="5.5" height="5.5" rx="1.2"/><rect x="1.5" y="9" width="5.5" height="5.5" rx="1.2"/><rect x="9" y="9" width="5.5" height="5.5" rx="1.2"/>'
    ),
    "messages": (
        '<path fill-rule="evenodd" d="M1.5 2h13v10h-6.5l-4 3.2V12h-2.5zM4.5 4v2h7V4zM4.5 8v2h4.5V8z"/>'
    ),
    "contacts": (
        '<mask id="pm"><rect width="16" height="16" fill="#fff"/><circle cx="6" cy="5.5" r="2.9" fill="#000" stroke="#000" stroke-width="2"/><path d="M0.6 14.5c0-3.3 2.3-5 5.4-5s5.4 1.7 5.4 5z" fill="#000" stroke="#000" stroke-width="2"/></mask><g mask="url(#pm)"><circle cx="11.3" cy="4.6" r="2.4"/><path d="M8 14.5c.3-3.4 1.6-5 4-5s3.5 1.6 3.5 5z"/></g><circle cx="6" cy="5.5" r="2.9"/><path d="M0.6 14.5c0-3.3 2.3-5 5.4-5s5.4 1.7 5.4 5z"/>'
    ),
    "pin": (
        '<path fill-rule="evenodd" d="M8 15.2s5.2-4.7 5.2-8.7a5.2 5.2 0 0 0-10.4 0c0 4 5.2 8.7 5.2 8.7zM8 4.5a2 2 0 1 0 0 4a2 2 0 1 0 0-4z"/>'
    ),
    "wifi": (
        '<path d="M2 7a8.5 8.5 0 0 1 12 0" stroke="currentColor" fill="none" stroke-linecap="square" stroke-width="2.2"/><path d="M5 10.2a4.3 4.3 0 0 1 6 0" stroke="currentColor" fill="none" stroke-linecap="square" stroke-width="2.2"/><rect x="6.6" y="12.2" width="2.8" height="2.8" rx="0.6"/>'
    ),
    "sun": (
        '<circle cx="8" cy="8" r="3.6"/><path d="M8 0.8v1.6M8 13.6v1.6M0.8 8h1.6M13.6 8h1.6M2.9 2.9l1.1 1.1M12 12l1.1 1.1M2.9 13.1l1.1-1.1M12 4l1.1-1.1" stroke="currentColor" fill="none" stroke-linecap="square" stroke-width="2"/>'
    ),
    "keyboard": (
        '<path fill-rule="evenodd" d="M2.5 3h11A1.5 1.5 0 0 1 15 4.5v7a1.5 1.5 0 0 1-1.5 1.5h-11A1.5 1.5 0 0 1 1 11.5v-7A1.5 1.5 0 0 1 2.5 3zM3 5v2h2V5zM7 5v2h2V5zM11 5v2h2V5zM4 9v2h8V9z"/>'
    ),
    "accessibility": (
        '<circle cx="8" cy="2.6" r="2.1"/><path d="M2.5 6.2l5.5 1 5.5-1M8 7.4v3.4M8 10.8L5.6 14.6M8 10.8l2.4 3.8" stroke="currentColor" fill="none" stroke-linecap="square" stroke-width="2.4" stroke-linejoin="round"/>'
    ),
    "radio": (
        '<circle cx="8" cy="8" r="2.2"/><path d="M4.4 3.6a6.2 6.2 0 0 0 0 8.8M11.6 3.6a6.2 6.2 0 0 1 0 8.8" stroke="currentColor" fill="none" stroke-linecap="butt" stroke-width="2.4"/>'
    ),
    "bell": (
        '<path d="M3 11.5V7.5a5 5 0 0 1 10 0v4l1.5 1.5h-13z"/><rect x="6" y="14.6" width="4" height="1.4" rx="0.7"/>'
    ),
    "gps": (
        '<path fill-rule="evenodd" d="M8 2.6a5.4 5.4 0 1 0 0 10.8a5.4 5.4 0 1 0 0-10.8zM8 5.2a2.8 2.8 0 1 1 0 5.6a2.8 2.8 0 1 1 0-5.6z"/><circle cx="8" cy="8" r="1"/><path d="M8 0.5v2M8 13.5v2M0.5 8h2M13.5 8h2" stroke="currentColor" fill="none" stroke-linecap="butt" stroke-width="2"/>'
    ),
    "lock": (
        '<path d="M5 7.5V5a3 3 0 0 1 6 0v2.5" stroke="currentColor" fill="none" stroke-linecap="square" stroke-width="2"/><path fill-rule="evenodd" d="M3.5 7h9A1 1 0 0 1 13.5 8v6.5a1 1 0 0 1-1 1h-9a1 1 0 0 1-1-1V8a1 1 0 0 1 1-1zM7 9.5v3h2v-3z"/>'
    ),
    "trash": (
        '<rect x="1.5" y="2.8" width="13" height="2"/><rect x="6" y="0.5" width="4" height="2.3"/><path d="M3 7h10l-.9 8.5H3.9z"/>'
    ),
    "search": (
        '<circle cx="6.5" cy="6.5" r="4.2" stroke="currentColor" fill="none" stroke-linecap="square" stroke-width="2.6"/><path d="M10 10l4.5 4.5" stroke="currentColor" fill="none" stroke-linecap="square" stroke-width="3"/>'
    ),
    "check": (
        '<path d="M3 8.5l3 3 7-7" stroke="currentColor" fill="none" stroke-linecap="square" stroke-width="2.6"/>'
    ),
}

# Pixel size per icon. Dock-tile variants are drawn at 20 px.
SIZES = {name: (20 if name.endswith("20") or name == "grid" else 16)
         for name in ICONS}
# The grid icon is used both on the dock (20 px) and in rows (16 px).
EXTRA = [("grid16", "grid", 16)]


def render(markup: str, px: int) -> Image.Image:
    svg = ('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16" '
           f'width="{px}" height="{px}" fill="#fff">'
           + markup.replace("currentColor", "#fff") + "</svg>")
    return Image.open(io.BytesIO(cairosvg.svg2png(bytestring=svg.encode()))).convert("RGBA")


def rasterise(markup: str, px: int) -> str:
    m = re.match(r'<mask id="\w+">(.*?)</mask><g mask="[^"]*">(.*?)</g>(.*)$',
                 markup, re.S)
    if m:
        # cairosvg drops the luminance mask that cuts the 2 px gap between
        # the two people, so apply it by hand: masked group alpha times
        # mask luminance, then the unmasked shapes on top.
        lum = render(m.group(1), px).convert("L")
        grp = render(m.group(2), px).getchannel("A")
        top = render(m.group(3), px).getchannel("A")
        alpha = Image.new("L", (px, px))
        alpha.putdata([max(t, g * l // 255) for t, g, l in
                       zip(top.getdata(), grp.getdata(), lum.getdata())])
    else:
        alpha = render(markup, px).getchannel("A")
    return "".join("%x" % min(15, (a + 8) // 17) for a in alpha.getdata())


def main() -> None:
    entries = [(n, n, SIZES[n]) for n in ICONS] + EXTRA
    out = ["-- Auto-generated by tools/gen_solid_icons.py. Do not edit.",
           "-- Solid design-proposal icons as 4-bit alpha maps: one hex digit",
           "-- per pixel, row-major. Drawn through ezui.dl.icon().",
           "return {"]
    for key, src, px in entries:
        out.append(f'    ["{key}"] = {{ size = {px}, a = "{rasterise(ICONS[src], px)}" }},')
    out.append("}")
    OUT.write_text("\n".join(out) + "\n")
    print(f"wrote {len(entries)} icons -> {OUT}")


if __name__ == "__main__":
    main()
