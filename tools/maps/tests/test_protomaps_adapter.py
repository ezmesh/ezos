"""adapt_protomaps: Protomaps basemap layers map onto the OpenMapTiles
names the renderer reads, and OpenMapTiles tiles pass through unchanged."""

import mapbox_vector_tile as mvt

import tdmap
from tdmap import F

def _square(props):
    return {"geometry": "POLYGON ((0 0, 4096 0, 4096 4096, 0 4096, 0 0))",
            "properties": props}


def test_openmaptiles_tile_is_untouched():
    decoded = {"transportation": {"features": [{"properties": {"class": "primary"}}]}}
    assert tdmap.adapt_protomaps(decoded) is decoded


def test_layers_and_classes_are_mapped():
    decoded = {
        "roads": {"features": [
            {"properties": {"kind": "major_road", "kind_detail": "secondary"}},
            {"properties": {"kind": "minor_road"}},
            {"properties": {"kind": "rail"}},
            {"properties": {"kind": "ferry"}},
        ]},
        "landuse": {"features": [{"properties": {"kind": "park"}},
                                 {"properties": {"kind": "industrial"}}]},
        "buildings": {"features": [{"properties": {}}]},
        "places": {"features": [
            {"properties": {"kind": "locality", "kind_detail": "town", "name": "A"}},
            {"properties": {"kind": "neighbourhood", "name": "B"}},
            {"properties": {"kind": "country", "name": "C"}},
        ]},
    }
    out = tdmap.adapt_protomaps(decoded)
    assert [f["properties"]["class"] for f in out["transportation"]["features"]] == \
        ["secondary", "residential", "rail"]
    assert [f["properties"]["class"] for f in out["landuse"]["features"]] == ["park"]
    assert out["building"] is decoded["buildings"]
    assert [f["properties"]["class"] for f in out["place"]["features"]] == ["town", "suburb"]


def test_protomaps_tile_renders_park_and_road():
    raw = mvt.encode([
        {"name": "earth", "features": [_square({"kind": "earth"})]},
        {"name": "landuse", "features": [_square({"kind": "park"})]},
        {"name": "roads", "features": [{
            "geometry": "LINESTRING (0 2048, 4096 2048)",
            "properties": {"kind": "major_road", "kind_detail": "primary"}}]},
    ], default_options={"y_coord_down": True})
    img = tdmap.render_vector_tile(raw, 15)
    colours = set(img.getdata())
    assert F.PARK in colours
    assert F.ROAD_MAJOR in colours
