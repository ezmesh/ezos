#!/bin/sh
# Host tests for the home node powerbank keep-alive (src/home/keepalive_proto.h):
# `power keepalive` argument parsing, status / NVS formatting, the pulse
# schedule, and the power-loss counter in src/home/battery_proto.h.
# Run from anywhere: sh tools/tests/home_keepalive/run.sh
set -e
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
out=${TMPDIR:-/tmp}/ezos_home_keepalive_test
${CXX:-c++} -std=c++17 -Wall -Wextra -Werror -O1 -fsanitize=address,undefined \
    -I"$root/src" "$here/test_home_keepalive.cpp" -o "$out"
"$out"
