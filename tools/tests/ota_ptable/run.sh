#!/bin/sh
# Host test for src/util/ota_ptable.h. Needs a C++ compiler.
set -e
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
${CXX:-c++} -std=c++17 -O1 -Wall -Wextra -Werror -fsanitize=address,undefined \
    -I"$root/src" "$here/test_ota_ptable.cpp" -o "$out/test_ota_ptable"
"$out/test_ota_ptable"
