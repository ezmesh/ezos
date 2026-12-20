#!/bin/sh
# Host tests for encrypted message history: the EZH1 seal format and
# HKDF (C++, OpenSSL stands in for PSA) and the tiered-store merge logic
# (Lua). Run from anywhere: sh tools/tests/history/run.sh
# Needs a C++17 compiler, OpenSSL's libcrypto and lua5.4 (or lua).
set -e
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
out=${TMPDIR:-/tmp}/ezos_history_test
${CXX:-c++} -std=c++17 -Wall -Wextra -Werror -O1 -fsanitize=address,undefined \
    -I"$here/shim" -I"$root/src" "$here/test_history_seal.cpp" \
    "$root/src/util/history_seal.cpp" "$here/ez_crypto_openssl.cpp" \
    -lcrypto -o "$out"
"$out"
LUA=${LUA:-$(command -v lua5.4 || command -v lua || true)}
if [ -z "$LUA" ]; then
    echo "history_merge: skipped (no Lua interpreter; set LUA=...)"
    exit 0
fi
cd "$root" && "$LUA" tools/tests/history/store.lua
