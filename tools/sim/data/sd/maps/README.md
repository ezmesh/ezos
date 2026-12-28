# greenwich.tdmap

Demo map for the simulator: Greenwich Park, London, bounds
W -0.020, S 51.462, E 0.019, N 51.492, zoom 12-15 (32 tiles). The
demo world's nodes and GPS loop sit inside it, and the demo makes it
the Map screen's default (`map_default` pref) when none is set.

Map data (c) OpenStreetMap contributors, available under the Open
Database License (ODbL): https://www.openstreetmap.org/copyright.
This file is a derived database and is distributed under the ODbL.

Built from the Protomaps daily basemap build of 2026-12-27:

    pmtiles extract https://build.protomaps.com/20261227.pmtiles greenwich.pmtiles \
        --bbox=-0.022,51.460,0.021,51.494 --maxzoom=15
    python tools/maps/make_map.py custom greenwich.pmtiles \
        --bounds=-0.020,51.462,0.019,51.492 --zoom 12,15 \
        -o greenwich.tdmap --region-name "Greenwich Park (demo)"

`tools/maps/tdmap.py` maps the Protomaps layer names onto the
OpenMapTiles ones (`adapt_protomaps`).
