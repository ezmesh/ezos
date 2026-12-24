#!/bin/sh
# Host test for src/util/pbkdf2_sha256.cpp. Needs a C++ compiler and libcrypto.
set -e
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
${CXX:-c++} -std=c++17 -O2 -Wall -Wextra -fsanitize=address,undefined \
    -I"$root/src" "$here/test_pbkdf2.cpp" "$root/src/util/pbkdf2_sha256.cpp" \
    -lcrypto -o "$out/test_pbkdf2"
"$out/test_pbkdf2"
