#!/bin/sh
set -eu
out=$(mktemp)
trap 'rm -f "$out"' EXIT
c++ -std=c++11 -Wall -Wextra -Werror "$(dirname "$0")/test.cpp" -o "$out"
"$out"
echo 'radio_monitor tests passed'
