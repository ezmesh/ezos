#!/bin/sh
# Host tests for the identity key storage rules (src/mesh/identity.cpp)
# and the passphrase wrap ceremony (src/mesh/identity_wrap.cpp).
# Needs a C++17 compiler and OpenSSL's libcrypto.
# Run from anywhere: sh tools/tests/identity/run.sh
set -e
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
out=${TMPDIR:-/tmp}/ezos_identity_test
inc="-I$here/shim -I$root/tools/tests/history/shim -I$root/tools/fuzz/shims -I$root/src"
for t in test_identity_store test_identity_wrap; do
    ${CXX:-c++} -std=c++17 -Wall -Wextra -Wno-sign-compare -O1 -fsanitize=address,undefined \
        -Wno-deprecated-declarations $inc \
        "$here/$t.cpp" "$root/src/mesh/identity.cpp" "$root/src/mesh/identity_wrap.cpp" \
        "$root/tools/tests/history/ez_crypto_openssl.cpp" -lcrypto -o "$out.$t"
    "$out.$t"
done
${CXX:-c++} -std=c++17 -Wall -Wextra -Werror -O1 -fsanitize=address,undefined \
    -I"$root/tools/fuzz/shims" -I"$root/src" "$here/test_node_table.cpp" -o "$out.nodes"
"$out.nodes"
