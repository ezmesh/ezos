#!/bin/sh
# Host tests for the relay spam filter (src/mesh/spam_filter.{h,cpp}):
# malformed drops, block / allow lists, trusted hashes, expiry, token
# buckets and the persisted blob. Run from anywhere: sh tools/tests/spam_filter/run.sh
set -e
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
out=${TMPDIR:-/tmp}/ezos_spam_filter_test
${CXX:-c++} -std=c++17 -Wall -Wextra -Werror -O1 -fsanitize=address,undefined \
    -I"$root/src" "$here/test_spam_filter.cpp" "$root/src/mesh/spam_filter.cpp" -o "$out"
"$out"
