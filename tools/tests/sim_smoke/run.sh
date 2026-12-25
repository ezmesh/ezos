#!/bin/sh
# Simulator smoke test: boot the native simulator (tools/sim) headless,
# check that it reaches the Desktop, and save a screenshot.
#
#   sh tools/tests/sim_smoke/run.sh
#
# Builds tools/sim if the binary is missing. Skips (exit 0) when the
# build prerequisites are absent -- SDL2 development files or the
# PlatformIO library checkout in LIBDEPS -- unless SIM_REQUIRED=1, which
# the simulator CI job sets so a broken setup fails instead.
#
# Environment:
#   SIM_BIN        simulator binary (default tools/sim/build/native/ezos-sim)
#   SIM_SHOT_DIR   where to keep the screenshots (default: a temp dir)
#   LIBDEPS        PlatformIO libdeps dir (default .pio/libdeps/t-deck-plus)
set -u
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
bin=${SIM_BIN:-$root/tools/sim/build/native/ezos-sim}

skip() {
    if [ "${SIM_REQUIRED:-}" = 1 ]; then echo "sim_smoke: $1" >&2; exit 1; fi
    echo "SKIP sim_smoke: $1"
    exit 0
}

if [ ! -x "$bin" ]; then
    libdeps=${LIBDEPS:-$root/.pio/libdeps/t-deck-plus}
    [ -d "$libdeps/Esp32Lua" ] || skip "no PlatformIO libraries in $libdeps (run 'pio pkg install')"
    if [ -z "${SDL2_CFLAGS:-}" ] && ! pkg-config --exists sdl2 2>/dev/null; then
        skip "SDL2 development files not found (libsdl2-dev)"
    fi
    echo "building the simulator..."
    make -C "$root/tools/sim" -j"$(nproc 2>/dev/null || echo 4)" native LIBDEPS="$libdeps" >/dev/null || exit 1
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
shots=${SIM_SHOT_DIR:-$work}
mkdir -p "$shots"
export SDL_VIDEODRIVER=dummy

# First boot: generates the identity and lands on onboarding. Mark
# onboarding done so the second boot goes to the Desktop.
"$bin" --headless --data "$work/state" --exit-after 4000 \
    --lua "ez.storage.set_pref('onboarded', '1')" >"$work/boot1.log" 2>&1 || {
    echo "first boot failed:"; tail -30 "$work/boot1.log"; exit 1; }

top_probe="local t = require('ezui.screen').peek(); print('SIM_TOP=' .. tostring(t and t.title))"
fail=0
for size in 320x240 480x222 240x135; do
    "$bin" --headless --data "$work/state" --size "$size" --exit-after 5000 \
        --lua "$top_probe" --screenshot "$shots/desktop-$size.bmp" >"$work/boot-$size.log" 2>&1
    rc=$?
    top=$(sed -n 's/.*SIM_TOP=//p' "$work/boot-$size.log" | tail -1)
    errors=$(grep -c "Lua Error" "$work/boot-$size.log")
    if [ $rc -ne 0 ] || [ "$top" != "Desktop" ] || [ ! -s "$shots/desktop-$size.bmp" ] || [ "$errors" -ne 0 ]; then
        echo "FAIL $size: exit=$rc top='$top' lua_errors=$errors"
        grep -A8 "Lua Error" "$work/boot-$size.log" | head -30
        tail -15 "$work/boot-$size.log"
        fail=1
    else
        echo "ok $size: Desktop, screenshot $shots/desktop-$size.bmp"
    fi
done
exit $fail
