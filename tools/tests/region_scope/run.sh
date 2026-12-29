#!/bin/sh
# Host test for MeshCore region scopes (src/mesh/region_scope.h).
# Run from anywhere: sh tools/tests/region_scope/run.sh
# Needs a C++17 compiler and OpenSSL's libcrypto.
set -e
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
out=${TMPDIR:-/tmp}/ezos_region_scope_test
${CXX:-c++} -std=c++17 -Wall -Wextra -Werror -O1 -fsanitize=address,undefined \
    -Wno-deprecated-declarations -I"$root/src" "$here/test_region_scope.cpp" -lcrypto -o "$out"
"$out"
