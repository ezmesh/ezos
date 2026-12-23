#!/bin/sh
# Host tests for the Meshtastic radio profile (src/hardware/radio_profile.h)
# and the Meshtastic wire-format reference (tools/meshtastic/mt_wire.py).
# The Python part needs the `cryptography` package.
# Run from anywhere: sh tools/tests/meshtastic/run.sh
set -e
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
out=${TMPDIR:-/tmp}/ezos_radio_profile_test
${CXX:-c++} -std=c++17 -Wall -Wextra -Werror -O1 -fsanitize=address,undefined \
    -I"$root/src" "$here/test_radio_profile.cpp" -o "$out"
"$out"
python3 "$here/test_mt_wire.py"
