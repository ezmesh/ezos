#!/bin/sh
# Host tests for the repeater forwarding policy (src/mesh/relay_policy.h):
# retransmit delay bounds, flood hop limits, loop detection, TRACE relay,
# DIRECT ACK forwarding and the airtime budget (src/mesh/airtime_budget.h).
# Run from anywhere: sh tools/tests/mesh_relay/run.sh
set -e
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
out=${TMPDIR:-/tmp}/ezos_mesh_relay_test
${CXX:-c++} -std=c++17 -Wall -Wextra -Werror -O1 -fsanitize=address,undefined \
    -I"$root/src" "$here/test_relay_policy.cpp" -o "$out"
"$out"
