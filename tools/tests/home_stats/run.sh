#!/bin/sh
# Host tests for the home node's 5-minute statistics (src/home/stats_proto.h):
# interval deltas (also across a counter wrap), noise aggregation, the
# kStats JSON encoding, and stats events in the catch-up ring.
# Run from anywhere: sh tools/tests/home_stats/run.sh
set -e
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
out=${TMPDIR:-/tmp}/ezos_home_stats_test
${CXX:-c++} -std=c++17 -Wall -Wextra -Werror -O1 -fsanitize=address,undefined \
    -I"$root/src" "$here/test_home_stats.cpp" "$root/src/home/lan_api_proto.cpp" -o "$out"
"$out"
