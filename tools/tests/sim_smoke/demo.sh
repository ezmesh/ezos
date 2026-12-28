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
    exit 0
fi
echo "FAIL sim demo:"; grep -E 'SIM_DEMO|Lua Error|demo' "$work/log" | tail -20
exit 1
