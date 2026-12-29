#!/bin/sh
# Screenshot a list of screens at several panel sizes, to see which
# layouts assume 320x240.
#
#   sh tools/sim/survey.sh [out_dir] [sizes] [screens]
#
# sizes:   space-separated WxH list (default "320x240 480x222 240x135")
# screens: space-separated Lua module names (default: the list below)
# Writes <out_dir>/<size>/<module>.bmp plus a log per run. Each run boots
# a fresh copy of an onboarded state directory, so runs are independent
# and go in parallel.
set -u
here=$(cd "$(dirname "$0")" && pwd)
bin=${SIM_BIN:-$here/build/native/ezos-sim}
out=${1:-sim-survey}
sizes=${2:-"320x240 480x222 240x135"}
screens=${3:-"screens.desktop screens.menu screens.chat.messages screens.chat.contacts
 screens.tools.map screens.tools.file_manager screens.tools.clock screens.tools.help
 screens.tools.terminal screens.tools.logs screens.tools.nearby screens.tools.radio_monitor
 screens.apps.calculator screens.apps.editor screens.apps.paint screens.games.snake
 screens.games.tetris screens.games.breakout screens.games.minesweeper screens.games.solitaire
 screens.settings.display_settings screens.settings.radio_settings screens.settings.storage
 screens.about screens.dev.kitchen_sink screens.onboarding.welcome"}
[ -x "$bin" ] || { echo "build the simulator first: make -C tools/sim native" >&2; exit 1; }
export SDL_VIDEODRIVER=dummy

seed=$(mktemp -d)
trap 'rm -rf "$seed"' EXIT
"$bin" --headless --data "$seed" --exit-after 4000 --lua "ez.storage.set_pref('onboarded', '1')" >/dev/null 2>&1

jobs=${JOBS:-$(nproc 2>/dev/null || echo 4)}
for size in $sizes; do
    mkdir -p "$out/$size"
    for mod in $screens; do
        echo "$size $mod"
    done
done | xargs -P "$jobs" -n 2 sh -c '
    size=$1; mod=$2; bin=$0
    state=$(mktemp -d); cp -r '"$seed"'/. "$state"/
    probe="local s = require(\"ezui.screen\"); local ok, err = pcall(function() local d = require(\"$mod\"); s.push(s.create(d, d.initial_state and d.initial_state() or {})) end); if not ok then print(\"SURVEY_ERR=\" .. tostring(err)) end"
    [ "$mod" = screens.desktop ] && probe="print(\"desktop\")"
    "$bin" --headless --data "$state" --size "$size" --exit-after 7000 --lua "$probe" \
        --screenshot "'"$out"'/$size/$mod.bmp" >"'"$out"'/$size/$mod.log" 2>&1
    rm -rf "$state"
' "$bin"
echo "screens in $out/<size>/; Lua errors:"
grep -l "Lua Error\|SURVEY_ERR" "$out"/*/*.log 2>/dev/null || echo "  none"
