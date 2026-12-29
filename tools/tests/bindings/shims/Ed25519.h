// Host stand-in for rweather/Crypto's Ed25519 with a real verify(), backed
// by OpenSSL in host/ed25519_openssl.cpp, so the tests can check
// ez.crypto.ed25519_verify against known signatures. Shadows the fuzzers'
// always-false shim (tools/fuzz/shims/Ed25519.h).
#pragma once
#include <cstddef>
#include <cstdint>
class Ed25519 {
public:
    static bool verify(const uint8_t signature[64], const uint8_t publicKey[32],
                       const void* message, size_t len);
};
