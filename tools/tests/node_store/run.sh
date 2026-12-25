#!/bin/sh
# Host tests for the Node Store codec (src/mesh/node_store_codec.cpp):
# restored nodes keep their persisted last-seen time across save/load
# cycles, and a corrupt header count does not drive a huge reserve().
# Run from anywhere: sh tools/tests/node_store/run.sh
set -e
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
out=${TMPDIR:-/tmp}/ezos_node_store_test
${CXX:-c++} -std=c++17 -Wall -Wextra -Werror -O1 -fsanitize=address,undefined \
    -I"$root/tools/fuzz/shims" -I"$root/src" \
    "$here/test_node_store.cpp" "$root/src/mesh/node_store_codec.cpp" -o "$out"
"$out"
