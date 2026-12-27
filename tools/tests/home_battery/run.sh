#!/bin/sh
# Host tests for the home node battery logic (src/home/battery_proto.h):
# LiPo percent curve, ADC_CTRL parsing, the voltage-trend charge state,
# the status fragment round trip and the battery fields of a stats event.
# Run from anywhere: sh tools/tests/home_battery/run.sh
set -e
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
out=${TMPDIR:-/tmp}/ezos_home_battery_test
${CXX:-c++} -std=c++17 -Wall -Wextra -Werror -O1 -fsanitize=address,undefined \
    -I"$root/src" "$here/test_home_battery.cpp" "$root/src/home/lan_api_proto.cpp" -o "$out"
"$out"
