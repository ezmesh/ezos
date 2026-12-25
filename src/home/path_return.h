// Size check for PATH return packets built by the home node companion.
// Kept free of hardware headers so the host tests can cover it.
#pragma once

#include <cstddef>

#include "../mesh/packet.h"

namespace home_path {

// Plaintext of a PATH return: [path_len byte][path][extra type][extra].
// On air it becomes [dest hash][src hash][MAC:2][ciphertext], where the
// ciphertext is the plaintext zero-padded to a 16-byte block.
inline bool pathReturnFits(size_t pathLen, size_t extraLen) {
    if (pathLen > MAX_PATH_SIZE) return false;
    size_t plain = 1 + pathLen + 1 + extraLen;
    if (plain > MAX_PACKET_PAYLOAD) return false;
    size_t padded = (plain + 15) / 16 * 16;
    return 2 + 2 + padded <= MAX_PACKET_PAYLOAD;
}

}  // namespace home_path
