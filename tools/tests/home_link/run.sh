#!/bin/sh
# Host tests for the home node (issues #185, #267): frame auth, replay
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
# MeshCore companion frame encoders shared by the home node and the T-Deck.
${CXX:-c++} -std=c++17 -Wall -Wextra -Werror -O1 -fsanitize=address,undefined \
    -I"$root/src" "$here/test_companion_proto.cpp" "$root/src/mesh/companion_proto.cpp" \
    -o "${out}_companion"
"${out}_companion"
# Weather feed codec (issue #267).
${CXX:-c++} -std=c++17 -Wall -Wextra -Werror -O1 -fsanitize=address,undefined \
    -I"$root/src" "$here/test_feed_wx.cpp" "$root/src/home/feed_wx.cpp" -o "${out}_wx"
"${out}_wx"
# PATH return sizing in the home companion.
${CXX:-c++} -std=c++17 -Wall -Wextra -Werror -O1 -fsanitize=address,undefined \
    -I"$root/src" "$here/test_path_return.cpp" -o "${out}_path"
"${out}_path"
# Mailbox sync over the mesh when the LAN link is down.
${CXX:-c++} -std=c++17 -Wall -Wextra -Werror -O1 -fsanitize=address,undefined \
    -I"$root/src" "$here/test_mesh_link.cpp" "$root/src/home/mesh_link_proto.cpp" \
    "$root/src/home/link_proto.cpp" -lcrypto -o "${out}_mesh"
"${out}_mesh"
# `loc` command: coordinate parsing and the rounded reply.
${CXX:-c++} -std=c++17 -Wall -Wextra -Werror -O1 -fsanitize=address,undefined \
    -I"$root/src" "$here/test_home_loc.cpp" -o "${out}_loc"
"${out}_loc"
# REQ sender lookup tries admin keys of never-heard T-Decks (#649).
${CXX:-c++} -std=c++17 -Wall -Wextra -Werror -O1 -fsanitize=address,undefined \
    -I"$root/src" "$here/test_req_sender.cpp" -o "${out}_reqsender"
"${out}_reqsender"
# Signal-test responder: who is answered, rate limits, reply body + path.
${CXX:-c++} -std=c++17 -Wall -Wextra -Werror -O1 -fsanitize=address,undefined \
    -I"$root/src" "$here/test_sigt_proto.cpp" -o "${out}_sigt"
"${out}_sigt"
# Dual request transport: multi-part trailers and the admin reply cache.
${CXX:-c++} -std=c++17 -Wall -Wextra -Werror -O1 -fsanitize=address,undefined \
    -I"$root/src" "$here/test_dual_req.cpp" "$root/src/mesh/datagram.cpp" \
    "$root/src/home/admin_proto.cpp" -o "${out}_dualreq"
"${out}_dualreq"
