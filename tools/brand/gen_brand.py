#!/usr/bin/env python3
"""Render the brand images (logo, app icons, favicons) from the 4-bit logo sources.

Sources are the design board's brightness maps:
  assets/system/logo_4bit_222x70.png          full "ezOS" logo (also baked into the boot splash)
  assets/system/logo_compact_4bit_104x56.png  compact "ez" mark (icons, favicons, avatar)

Each 4-bit level maps onto six flat colour bands built from the Mint accent, exactly as
the board renders them: band 0 is transparent, the rest run ink -> deep -> accent -> highlight.

  python tools/brand/gen_brand.py
"""
import io
from pathlib import Path
from PIL import Image

ROOT = Path(__file__).resolve().parents[2]
FULL = ROOT / "assets/system/logo_4bit_222x70.png"
COMPACT = ROOT / "assets/system/logo_compact_4bit_104x56.png"
BRAND = ROOT / "assets/brand"
INK = (10, 14, 16)
ACC = (0x7F, 0xE3, 0xC4)
DEEP = (0x1F, 0x8A, 0x7A)
BAND = [0, 0, 0, 1, 1, 1, 2, 2, 3, 3, 4, 4, 4, 5, 5, 5]


def mix(a, b, m):
    return tuple(round(v + (b[i] - v) * m) for i, v in enumerate(a))


def rgb565(c):
    return (c[0] & 0xF8, c[1] & 0xFC, c[2] & 0xF8)


BANDS = [rgb565(c) for c in (INK, mix(INK, DEEP, .55), DEEP, mix(DEEP, ACC, .55), ACC,
                              mix(ACC, (255, 255, 255), .6))]


def render(src):
    """4-bit brightness map -> RGBA at 1x, band 0 transparent."""
    g = Image.open(src).convert("RGBA")
    out = Image.new("RGBA", g.size)
    px = out.load()
    for y in range(g.height):
        for x in range(g.width):
            b = BAND[round(g.getpixel((x, y))[0] / 17)]
            px[x, y] = BANDS[b] + (255,) if b else (0, 0, 0, 0)
    return out


def svg(img, bg=None, size=None, offset=(0, 0), scale=1):
    """Pixel-exact SVG: one rect per horizontal run of equal colour."""
    w, h = size or img.size
    parts = [f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {w} {h}" shape-rendering="crispEdges">']
    if bg:
        parts.append(f'<rect width="{w}" height="{h}" fill="#{bg[0]:02X}{bg[1]:02X}{bg[2]:02X}"/>')
    px = img.load()
    ox, oy = offset
    for y in range(img.height):
        x = 0
        while x < img.width:
            c = px[x, y]
            x0 = x
            while x < img.width and px[x, y] == c:
                x += 1
            if c[3]:
                parts.append(f'<rect x="{ox + x0 * scale}" y="{oy + y * scale}" width="{(x - x0) * scale}" '
                             f'height="{scale}" fill="#{c[0]:02X}{c[1]:02X}{c[2]:02X}"/>')
    parts.append("</svg>\n")
    return "\n".join(parts)


def icon(mark, size):
    """Avatar composition: ink square, mark at 4/512 of the side, nudged up 4/512."""
    big = Image.new("RGBA", (512, 512), INK + (255,))
    m = mark.resize((mark.width * 4, mark.height * 4), Image.NEAREST)
    big.alpha_composite(m, ((512 - m.width) // 2, (512 - m.height) // 2 - 4))
    return big if size == 512 else big.resize((size, size), Image.LANCZOS)


def main():
    full, mark = render(FULL), render(COMPACT)
    logo = Image.new("RGBA", (full.width * 2 + 84, full.height * 2 + 20), INK + (255,))
    logo.alpha_composite(full.resize((full.width * 2, full.height * 2), Image.NEAREST), (42, 10))
    logo.save(BRAND / "ezos-logo.png")
    (BRAND / "ezos-logo.svg").write_text(svg(full, bg=INK, size=(full.width + 42, full.height + 10), offset=(21, 5)))
    (BRAND / "ezos-logo-transparent.svg").write_text(svg(full))
    for s in (16, 32, 48, 180, 192, 512):
        icon(mark, s).convert("RGB").save(BRAND / f"ezos-icon-{s}.png")
    icon_svg = svg(mark, bg=INK, size=(128, 128), offset=(12, 35), scale=1)
    (BRAND / "ezos-icon.svg").write_text(icon_svg)
    for dst in (ROOT / "console/public/favicon.svg", ROOT / "tools/docs_site/favicon.svg"):
        dst.write_text(icon_svg)
    ico = icon(mark, 512).convert("RGB")
    ico.save(ROOT / "console/public/favicon.ico", sizes=[(16, 16), (32, 32), (48, 48)])
    print("brand images written")


if __name__ == "__main__":
    main()
