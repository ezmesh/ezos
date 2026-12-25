#!/bin/sh
# Host tests for the home node LAN logging push and send API (issue #576):
# UTF-8 sanitising, JSON encoding, the event ring, URL / request / body
# parsing, bearer auth, rate limit, channel allow-list and identity routing.
# Run from anywhere: sh tools/tests/home_api/run.sh
set -e
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
out=${TMPDIR:-/tmp}/ezos_home_api_test
${CXX:-c++} -std=c++17 -Wall -Wextra -Werror -O1 -fsanitize=address,undefined \
    -I"$root/src" "$here/test_home_api.cpp" "$root/src/home/lan_api_proto.cpp" -o "$out"
"$out"
