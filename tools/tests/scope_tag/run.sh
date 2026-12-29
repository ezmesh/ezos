#!/bin/sh
# Host test for home-node region-scope tagging (src/home/scope_tag.h) and
# its JSON fields (lan_api_proto.cpp).
# Run from anywhere: sh tools/tests/scope_tag/run.sh
# Needs a C++17 compiler and OpenSSL's libcrypto.
set -e
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
out=${TMPDIR:-/tmp}/ezos_scope_tag_test
${CXX:-c++} -std=c++17 -Wall -Wextra -Werror -O1 -fsanitize=address,undefined \
    -Wno-deprecated-declarations -I"$root/src" "$here/test_scope_tag.cpp" \
    "$root/src/home/lan_api_proto.cpp" -lcrypto -o "$out"
"$out"
