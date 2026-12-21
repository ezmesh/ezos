#!/bin/sh
# Host test for the on-air timestamp source (src/mesh/wire_clock.h).
# Run from anywhere: sh tools/tests/wire_clock/run.sh
set -e
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
out=${TMPDIR:-/tmp}/ezos_wire_clock_test
${CXX:-c++} -std=c++17 -Wall -Wextra -Werror -O1 -fsanitize=address,undefined \
    -I"$root/src" "$here/test_wire_clock.cpp" -o "$out"
"$out"
