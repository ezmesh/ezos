#!/bin/sh
# Resolution test: boot the native simulator headless at each panel size
# of the supported devices and open a list of main screens. Fails when a
# screen raises a Lua error or draws outside the panel (see
# bounds_probe.lua for what counts).
#
#   sh tools/tests/sim_smoke/screens.sh
#
# Same build / skip rules as run.sh (SIM_REQUIRED=1 turns a missing
# simulator into a failure).
#
# Environment:
#   SIM_BIN        simulator binary (default tools/sim/build/native/ezos-sim)
#   SIM_SIZES      panel sizes (default "320x240 480x222 240x135")
#   SIM_SCREENS    screen modules (default: the list below)
#   SIM_SHOT_DIR   keep a screenshot per size/screen here
#   JOBS           parallel simulator runs (default: nproc)
set -u
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
bin=${SIM_BIN:-$root/tools/sim/build/native/ezos-sim}

skip() {
    if [ "${SIM_REQUIRED:-}" = 1 ]; then echo "sim_screens: $1" >&2; exit 1; fi
    echo "SKIP sim_screens: $1"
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

sizes=${SIM_SIZES:-"320x240 480x222 240x135"}
screens=${SIM_SCREENS:-"screens.desktop screens.menu screens.chat.messages
 screens.chat.contacts screens.settings.display_settings screens.settings.radio_settings
 screens.apps.calculator screens.apps.paint screens.tools.radio_monitor
 screens.tools.clock screens.tools.logs screens.tools.help
 screens.games.snake screens.games.tetris screens.games.breakout
 screens.games.minesweeper screens.games.sudoku screens.games.solitaire"}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export SDL_VIDEODRIVER=dummy

# One onboarded state directory, copied for every run.
timeout 60 "$bin" --headless --data "$work/seed" --exit-after 4000 \
    --lua "ez.storage.set_pref('onboarded', '1')" >"$work/seed.log" 2>&1 || {
    echo "first boot failed:"; tail -30 "$work/seed.log"; exit 1; }

for size in $sizes; do
    for mod in $screens; do echo "$size $mod"; done
done | # xargs appends "size mod" after the fixed arguments given to sh -c.
xargs -P "${JOBS:-$(nproc 2>/dev/null || echo 4)}" -n 2 sh -c '
    bin=$0; work=$1; probe=$2; shots=$3; size=$4; mod=$5
    state=$(mktemp -d "$work/state.XXXXXX"); cp -r "$work/seed/." "$state/"
    shot=""
    [ -n "$shots" ] && { mkdir -p "$shots/$size"; shot="--screenshot $shots/$size/$mod.bmp"; }
    timeout 60 "$bin" --headless --data "$state" --size "$size" --exit-after 5000 \
        --lua "SIM_MOD = \"$mod\"
$(cat "$probe")" $shot >"$work/$size-$mod.log" 2>&1
    echo "rc=$?" >>"$work/$size-$mod.log"
    rm -rf "$state"
' "$bin" "$work" "$here/bounds_probe.lua" "${SIM_SHOT_DIR:-}" 2>/dev/null

fail=0
for size in $sizes; do
    for mod in $screens; do
        log="$work/$size-$mod.log"
        if [ ! -f "$log" ]; then echo "FAIL $size $mod: no log"; fail=1; continue; fi
        rc=$(sed -n 's/^rc=//p' "$log")
        errs=$(grep -c "Lua Error\|SIM_PUSH_ERR" "$log")
        oob=$(grep -c "SIM_OOB=" "$log")
        if [ "$rc" != 0 ] || [ "$errs" -ne 0 ] || [ "$oob" -ne 0 ]; then
            echo "FAIL $size $mod: exit=$rc lua_errors=$errs out_of_bounds=$oob"
            grep -A6 "Lua Error\|SIM_PUSH_ERR" "$log" | head -12
            grep "SIM_OOB=" "$log" | head -5
            fail=1
        else
            echo "ok   $size $mod"
        fi
    done
done
exit $fail
