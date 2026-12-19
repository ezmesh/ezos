"""Polygon holes must stay unpainted (issue #178: Flevoland drawn as water)."""
from PIL import Image, ImageDraw

import tdmap

EXTENT = 4096
BG, WATER = 0, 1


def _render(geometry):
    img = Image.new("L", (256, 256), BG)
    tdmap._render_polygon(ImageDraw.Draw(img), geometry, EXTENT, WATER)
    return img


def _sq(x0, y0, x1, y1):
    return [[x0, y0], [x1, y0], [x1, y1], [x0, y1], [x0, y0]]


def test_polygon_hole_keeps_background():
    img = _render({"type": "Polygon",
                   "coordinates": [_sq(0, 0, 4096, 4096), _sq(1024, 1024, 3072, 3072)]})
    assert img.getpixel((20, 20)) == WATER      # exterior
    assert img.getpixel((128, 128)) == BG       # inside the hole


def test_multipolygon_holes_per_polygon():
    img = _render({"type": "MultiPolygon", "coordinates": [
        [_sq(0, 0, 2048, 4096), _sq(512, 1024, 1536, 3072)],
        [_sq(2048, 0, 4096, 4096)],
    ]})
    assert img.getpixel((64, 128)) == BG        # hole in the first polygon
    assert img.getpixel((10, 10)) == WATER
    assert img.getpixel((200, 128)) == WATER    # second polygon, no hole
