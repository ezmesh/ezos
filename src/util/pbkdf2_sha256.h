#pragma once

// PBKDF2-HMAC-SHA256 (RFC 8018) with the HMAC inner and outer states
// hashed once, so each iteration is exactly two SHA-256 compressions.
//
// Why not PSA's PSA_ALG_PBKDF2_HMAC: mbedtls 4 re-runs the HMAC key
// setup on every iteration and sends each tiny hash through the SHA
// peripheral driver's full acquire/start/finish path. Measured on the
// T-Deck that is ~590 us per iteration, so 100k iterations took ~60 s.
// The firmware plugs the SHA peripheral in through Pbkdf2Iterate (see
// ez_crypto.cpp), ~8.5 us per iteration (100k in ~0.85 s); the portable
// software compression here is the fallback and the host-test path.
// Output is the standard PBKDF2 value, bit-identical to the PSA path.
//
// No hardware headers: tools/tests/pbkdf2 builds this on the host.

#include <cstddef>
#include <cstdint>

namespace ezcrypto {

// Runs `count` PBKDF2 iterations: u = HMAC(u) from the given inner/outer
// midstates, acc ^= u. State and u/acc words are SHA-256 words (the
// big-endian digest words as host integers). Lets the firmware plug in
// the hardware SHA engine; the default is the software compression.
typedef void (*Pbkdf2Iterate)(const uint32_t inner[8], const uint32_t outer[8],
                              uint32_t u[8], uint32_t acc[8], uint32_t count, void* ctx);

void pbkdf2IterateSoft(const uint32_t inner[8], const uint32_t outer[8],
                       uint32_t u[8], uint32_t acc[8], uint32_t count, void* ctx);

// Called after every `progressEvery` iterations (and at the end of each
// output block) with (done, total), where total is iterations * blocks. Return false to abort (the output is
// then wiped and the function returns false). May be null.
typedef bool (*Pbkdf2Progress)(uint32_t done, uint32_t total, void* ctx);

bool pbkdf2Sha256Soft(const uint8_t* pw, size_t pwLen,
                      const uint8_t* salt, size_t saltLen,
                      uint32_t iterations, uint8_t* out, size_t outLen,
                      Pbkdf2Progress progress = nullptr, void* ctx = nullptr,
                      uint32_t progressEvery = 2048,
                      Pbkdf2Iterate iterate = nullptr, void* iterCtx = nullptr);

}  // namespace ezcrypto
