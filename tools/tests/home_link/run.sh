#!/bin/sh
# Host tests for the home-node LAN link (issue #185): frame auth, replay
# window, rate cap, seen-table dedup and RF-heard suppression.
# Run from anywhere: sh tools/tests/home_link/run.sh
# Needs a C++17 compiler and OpenSSL's libcrypto (HMAC-SHA256 reference).
set -e
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
out=${TMPDIR:-/tmp}/ezos_home_link_test
${CXX:-c++} -std=c++17 -Wall -Wextra -Werror -O1 -fsanitize=address,undefined \
    -I"$root/src" "$here/test_home_link.cpp" "$root/src/home/link_proto.cpp" \
    -lcrypto -o "$out"
"$out"
# Admin protocol (pairing, sealed commands, admin list) and mailbox store.
${CXX:-c++} -std=c++17 -Wall -Wextra -Werror -O1 -fsanitize=address,undefined \
    -I"$root/src" "$here/test_home_admin.cpp" "$root/src/home/admin_proto.cpp" \
    "$root/src/home/mailbox_store.cpp" -lcrypto -o "${out}_admin"
"${out}_admin"
# OTA manifest parsing and version ordering.
${CXX:-c++} -std=c++17 -Wall -Wextra -Werror -O1 -fsanitize=address,undefined \
    -I"$root/src" "$here/test_home_ota.cpp" "$root/src/home/ota_manifest.cpp" \
    -o "${out}_ota"
"${out}_ota"
# Compressed OTA stream (inflate, snapshot/resume). The firmware uses the
# ESP32-S3 ROM tinfl; the host test links miniz.c from the pinned miniz
# release (downloaded once and checked against its SHA-256, or taken from
# MINIZ_DIR). Needs zlib for the reference stream.
miniz_dir=${MINIZ_DIR:-${TMPDIR:-/tmp}/ezos_miniz_3.0.2}
if [ ! -f "$miniz_dir/miniz.c" ]; then
    mkdir -p "$miniz_dir"
    curl -fsSL -o "$miniz_dir/miniz.zip" \
        https://github.com/richgel999/miniz/releases/download/3.0.2/miniz-3.0.2.zip
    echo "ada38db0b703a56d3dd6d57bf84a9c5d664921d870d8fea4db153979fb5332c5  $miniz_dir/miniz.zip" \
        | sha256sum -c - >/dev/null
    (cd "$miniz_dir" && unzip -o -q miniz.zip miniz.c miniz.h)
fi
# Without the zlib-compatible names miniz.h can sit next to zlib.h.
mz_flags="-DMINIZ_NO_ZLIB_COMPATIBLE_NAMES= -I$miniz_dir"
${CC:-cc} -O1 -w $mz_flags -fsanitize=address,undefined -c "$miniz_dir/miniz.c" -o "${out}_miniz.o"
${CXX:-c++} -std=c++17 -Wall -Wextra -Werror -O1 -fsanitize=address,undefined $mz_flags \
    -I"$root/src" "$here/test_home_zstream.cpp" "$root/src/home/ota_zstream.cpp" \
    "${out}_miniz.o" -lz -o "${out}_z"
"${out}_z"
