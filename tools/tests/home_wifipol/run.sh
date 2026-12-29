#!/bin/sh
# Host tests for the home node planned WiFi-off policy
# (src/home/wifi_policy_proto.h): `power wifi` argument parsing, status /
# NVS formatting, the battery hysteresis and the night window.
# Run from anywhere: sh tools/tests/home_wifipol/run.sh
set -e
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
out=${TMPDIR:-/tmp}/ezos_home_wifipol_test
${CXX:-c++} -std=c++17 -Wall -Wextra -Werror -O1 -fsanitize=address,undefined \
    -I"$root/src" "$here/test_home_wifipol.cpp" -o "$out"
"$out"
