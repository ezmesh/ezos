#!/bin/sh
# Host tests for the Meshtastic radio profile (src/hardware/radio_profile.h),
# the firmware wire format (src/mesh/meshtastic_wire.cpp, known-answer
# vectors, AES-CTR from libcrypto) and the Python reference
# (tools/meshtastic/mt_wire.py, needs the `cryptography` package).
# Run from anywhere: sh tools/tests/meshtastic/run.sh
set -e
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
out=${TMPDIR:-/tmp}/ezos_radio_profile_test
${CXX:-c++} -std=c++17 -Wall -Wextra -Werror -O1 -fsanitize=address,undefined \
    -I"$root/src" "$here/test_radio_profile.cpp" -o "$out"
"$out"
${CXX:-c++} -std=c++17 -Wall -Wextra -Werror -O1 -fsanitize=address,undefined \
    -I"$root/src" "$here/test_wire.cpp" "$root/src/mesh/meshtastic_wire.cpp" \
    -o "$out" -lcrypto
"$out"
python3 "$here/test_mt_wire.py"
