#!/bin/sh
# Demo world test: boots the native simulator with --demo (sped up 10x)
# and checks that neighbours, #demo messages, a GPS fix, WiFi and a DM
# round trip with the demo contact all arrive within a few seconds.
#
#   sh tools/tests/sim_smoke/demo.sh
#
# Needs a built simulator (run.sh builds it). Environment as in run.sh.
set -u
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
bin=${SIM_BIN:-$root/tools/sim/build/native/ezos-sim}
if [ ! -x "$bin" ]; then
    [ "${SIM_REQUIRED:-}" = 1 ] && { echo "demo: no simulator at $bin" >&2; exit 1; }
    echo "SKIP sim demo: no simulator at $bin"; exit 0
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export SDL_VIDEODRIVER=dummy
timeout 90 "$bin" --headless --demo --demo-speed 10 --data "$work/state" \
    --exit-after 6000 --lua-wait 8000 --lua "$(cat "$here/demo_probe.lua")" >"$work/log" 2>&1
if grep -q '^SIM_DEMO_OK' "$work/log" && ! grep -q 'Lua Error' "$work/log"; then
    echo "PASS sim demo"
else
    echo "FAIL sim demo:"; grep -E 'SIM_DEMO|Lua Error|demo' "$work/log" | tail -20
    exit 1
fi

# Map: with the bundled SD contents, the demo makes greenwich.tdmap the
# default map, so opening the Map must load it and draw tiles. A map
# screen without tiles is a flat background plus overlays (a handful of
# colours); drawn tiles add the palette's land/park/road/building shades.
mkdir -p "$work/map"
cp -r "$root/tools/sim/data/sd" "$work/map/sd"
timeout 90 "$bin" --headless --demo --demo-speed 10 --data "$work/map" \
    --exit-after 4000 --lua-wait 5000 --screenshot "$work/map.bmp" \
    --lua "$(cat "$here/map_probe.lua")" >"$work/maplog" 2>&1
colours=$(python3 "$here/bmp_colours.py" "$work/map.bmp" 2>/dev/null || echo 0)
if grep -q '^SIM_MAP_OK' "$work/maplog" && ! grep -q 'Lua Error' "$work/maplog" && [ "$colours" -ge 12 ]; then
    echo "PASS sim demo map ($colours colours)"
    exit 0
fi
echo "FAIL sim demo map ($colours colours):"; grep -E 'SIM_MAP|Lua Error' "$work/maplog" | tail -20
exit 1
