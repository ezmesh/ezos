// Host stand-in for util/ez_crypto.cpp (which sits on PSA / mbedTLS hardware
// acceleration). These are NOT real cryptographic primitives: they are cheap
// deterministic functions with the same signatures, output sizes and failure
// conditions, so the fuzzer exercises the Lua binding glue (argument checks,
// buffer sizing, ownership) rather than the crypto itself.
#include "util/ez_crypto.h"
#include <cstring>

namespace ezcrypto {
namespace {
void mix(const uint8_t* a, size_t an, const uint8_t* b, size_t bn, uint8_t* out, size_t outLen) {
    uint64_t h = 1469598103934665603ull;
    for (size_t i = 0; i < an; ++i) h = (h ^ a[i]) * 1099511628211ull;
    for (size_t i = 0; i < bn; ++i) h = (h ^ b[i]) * 1099511628211ull;
    for (size_t i = 0; i < outLen; ++i) { h = (h ^ i) * 1099511628211ull; out[i] = (uint8_t)(h >> 24); }
}
}  // namespace

bool init() { return true; }
bool sha256(const uint8_t* d, size_t n, uint8_t out[32]) { mix(d, n, nullptr, 0, out, 32); return true; }
bool sha512(const uint8_t* d, size_t n, uint8_t out[64]) { mix(d, n, nullptr, 0, out, 64); return true; }
bool hmacSha256(const uint8_t* k, size_t kn, const uint8_t* d, size_t n, uint8_t out[32]) {
    mix(k, kn, d, n, out, 32);
    return true;
}
bool aes128EcbEncrypt(const uint8_t key[16], const uint8_t* in, uint8_t* out, size_t len) {
    if (len % 16) return false;
    for (size_t i = 0; i < len; ++i) out[i] = in[i] ^ key[i % 16];
    return true;
}
bool aes128EcbDecrypt(const uint8_t key[16], const uint8_t* in, uint8_t* out, size_t len) {
    return aes128EcbEncrypt(key, in, out, len);
}
bool pbkdf2Sha256(const uint8_t* pw, size_t pn, const uint8_t* salt, size_t sn,
                  uint32_t iterations, uint8_t* out, size_t outLen) {
    if (iterations == 0) return false;
    mix(pw, pn, salt, sn, out, outLen);
    return true;
}
bool aesGcmEncrypt(const uint8_t* key, size_t kn, const uint8_t* nonce, size_t nn,
                   const uint8_t* aad, size_t an, const uint8_t* pt, size_t pn, uint8_t* out) {
    if (kn != 16 && kn != 24 && kn != 32) return false;
    if (nn == 0) return false;
    for (size_t i = 0; i < pn; ++i) out[i] = pt[i] ^ key[i % kn];
    uint8_t seed[16];
    mix(key, kn, nonce, nn, seed, 16);
    mix(seed, 16, aad, an, out + pn, 16);
    return true;
}
bool aesGcmDecrypt(const uint8_t* key, size_t kn, const uint8_t* nonce, size_t nn,
                   const uint8_t* aad, size_t an, const uint8_t* ct, size_t ctLen, uint8_t* out) {
    if (kn != 16 && kn != 24 && kn != 32) return false;
    if (nn == 0 || ctLen < 16) return false;
    size_t pn = ctLen - 16;
    uint8_t seed[16], tag[16];
    mix(key, kn, nonce, nn, seed, 16);
    mix(seed, 16, aad, an, tag, 16);
    if (memcmp(tag, ct + pn, 16) != 0) return false;
    for (size_t i = 0; i < pn; ++i) out[i] = ct[i] ^ key[i % kn];
    return true;
}
}  // namespace ezcrypto
