// HKDF-SHA256 (RFC 5869) on top of ezcrypto::hmacSha256.
//
// Header-only so it builds wherever ez_crypto.cpp does (T-Deck and the
// Heltec home node) and in the host tests, which supply an OpenSSL
// implementation of hmacSha256.
#pragma once

#include <cstddef>
#include <cstdint>
#include <cstring>
#include "ez_crypto.h"

namespace ezcrypto {

// Derive outLen (<= 255 * 32) bytes from ikm. An empty salt means 32
// zero bytes, as the RFC specifies. Returns false if outLen is too large
// or an HMAC call fails. Intermediate keys are wiped before returning.
inline bool hkdfSha256(const uint8_t* salt, size_t saltLen,
                       const uint8_t* ikm, size_t ikmLen,
                       const uint8_t* info, size_t infoLen,
                       uint8_t* out, size_t outLen) {
    if (outLen > 255 * 32 || infoLen > 256) return false;
    static const uint8_t zeros[32] = {0};
    if (!salt || saltLen == 0) { salt = zeros; saltLen = sizeof(zeros); }
    uint8_t prk[32];
    if (!hmacSha256(salt, saltLen, ikm, ikmLen, prk)) return false;
    uint8_t t[32];
    uint8_t buf[32 + 256 + 1];
    size_t tLen = 0, done = 0;
    bool ok = true;
    for (uint8_t i = 1; done < outLen; i++) {
        size_t n = 0;
        memcpy(buf, t, tLen); n += tLen;
        if (infoLen) { memcpy(buf + n, info, infoLen); n += infoLen; }
        buf[n++] = i;
        if (!hmacSha256(prk, sizeof(prk), buf, n, t)) { ok = false; break; }
        tLen = 32;
        size_t take = outLen - done < 32 ? outLen - done : 32;
        memcpy(out + done, t, take);
        done += take;
    }
    volatile uint8_t* p = prk;
    for (size_t i = 0; i < sizeof(prk); i++) p[i] = 0;
    p = t;
    for (size_t i = 0; i < sizeof(t); i++) p[i] = 0;
    p = buf;
    for (size_t i = 0; i < sizeof(buf); i++) p[i] = 0;
    return ok;
}

}  // namespace ezcrypto
