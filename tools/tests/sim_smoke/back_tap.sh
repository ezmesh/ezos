#!/bin/sh
# Simulator check: a tap on the top-bar back chevron pops the screen, on
# normal and fullscreen (Menu) screens, in normal and large text size.
#
#   sh tools/tests/sim_smoke/back_tap.sh
#
# Same prerequisites and SIM_REQUIRED / SIM_BIN behaviour as run.sh,
# except that it never builds: run run.sh (or make -C tools/sim) first.
set -u
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
bin=${SIM_BIN:-$root/tools/sim/build/native/ezos-sim}
if [ ! -x "$bin" ]; then
    if [ "${SIM_REQUIRED:-}" = 1 ]; then echo "back_tap: no simulator at $bin" >&2; exit 1; fi
    echo "SKIP back_tap: no simulator at $bin"; exit 0
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export SDL_VIDEODRIVER=dummy
"$bin" --headless --data "$work/state" --exit-after 4000 \
    --lua "ez.storage.set_pref('onboarded', '1')" >"$work/boot1.log" 2>&1 || {
    echo "first boot failed:"; tail -30 "$work/boot1.log"; exit 1; }
fail=0
for ts in normal large; do
    "$bin" --headless --data "$work/state" --exit-after 3000 --lua-wait 9000 \
        --lua "SIM_BACKTAP_SIZE='$ts'; $(cat "$here/back_tap_probe.lua")" >"$work/$ts.log" 2>&1
    if grep -q SIM_BACKTAP_OK "$work/$ts.log"; then
        echo "ok   back tap ($ts text)"
    else
        echo "FAIL back tap ($ts text): $(sed -n 's/.*SIM_BACKTAP_FAIL=//p' "$work/$ts.log")"
        grep -A8 "Lua Error" "$work/$ts.log" | head -20
        fail=1
    fi
done
exit $fail
