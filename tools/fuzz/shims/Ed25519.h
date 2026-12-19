// Host stand-in for rweather/Crypto's Ed25519. verify() reads every input
// byte (so AddressSanitizer checks the lengths the binding passes) and then
// reports failure.
#pragma once
#include <cstddef>
#include <cstdint>
class Ed25519 {
public:
    static bool verify(const uint8_t signature[64], const uint8_t publicKey[32],
                       const void* message, size_t len) {
        volatile uint8_t sink = 0;
        for (int i = 0; i < 64; ++i) sink = sink ^ signature[i];
        for (int i = 0; i < 32; ++i) sink = sink ^ publicKey[i];
        const auto* m = static_cast<const uint8_t*>(message);
        for (size_t i = 0; i < len; ++i) sink = sink ^ m[i];
        return false;
    }
};
