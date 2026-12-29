// MeshCore datagram crypto (upstream Utils::encryptThenMAC /
// MACThenDecrypt): AES-128-ECB with the first 16 secret bytes, zero
// padded, prefixed by a 2-byte HMAC-SHA256 tag keyed with the full 32-byte
// secret. Shared by the companion (main identity) and the extra
// identities (idents.cpp).
#pragma once

#include <cstddef>
#include <cstdint>

namespace homedm {

// Writes [mac:2][ciphertext] to out; returns its length, 0 on error.
size_t encryptThenMac(const uint8_t secret[32], const uint8_t* plain, size_t len, uint8_t* out);
// Verifies and decrypts [mac:2][ciphertext]; returns the plaintext
// length (a multiple of 16), 0 when the tag does not match.
size_t macThenDecrypt(const uint8_t secret[32], const uint8_t* in, size_t len, uint8_t* out);

}  // namespace homedm
