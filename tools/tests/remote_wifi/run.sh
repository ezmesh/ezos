#!/bin/sh
# Host tests for the WiFi remote-control framing (issue #320): handshake,
# key derivation, sealed records (replay / reorder / tamper), paired-host
# list, LAN address filter, plus known-answer vectors that the Python
# host transport (tools/remote/ez_remote_wifi.py) must match.
# Run from anywhere: sh tools/tests/remote_wifi/run.sh
# Needs a C++17 compiler, OpenSSL's libcrypto and python3 with cryptography.
set -e
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
out=${TMPDIR:-/tmp}/ezos_remote_wifi_test
${CXX:-c++} -std=c++17 -Wall -Wextra -Werror -O1 -fsanitize=address,undefined \
    -I"$root/src" "$here/test_remote_wifi.cpp" "$root/src/remote/wifi_proto.cpp" \
    -lcrypto -o "$out"
"$out"
python3 "$here/test_wifi_py.py"
