// Copied from tools/fuzz/shims/mbedtls/base64.h.
// Host re-implementation of mbedtls_base64_encode/decode following the
// mbedTLS 3.x semantics, in particular the destination-size checks: a
// binding that undersizes its buffer is caught by AddressSanitizer here.
#pragma once
#include <cstddef>
#include <cstdint>

#define MBEDTLS_ERR_BASE64_BUFFER_TOO_SMALL -0x002A
#define MBEDTLS_ERR_BASE64_INVALID_CHARACTER -0x002C

inline int mbedtls_base64_encode(unsigned char* dst, size_t dlen, size_t* olen,
                                 const unsigned char* src, size_t slen) {
    static const char tbl[] =
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    if (slen == 0) { *olen = 0; return 0; }
    size_t n = (slen + 2) / 3 * 4;
    if (dlen < n + 1) { *olen = n + 1; return MBEDTLS_ERR_BASE64_BUFFER_TOO_SMALL; }
    unsigned char* p = dst;
    size_t i = 0;
    for (; i + 2 < slen; i += 3) {
        uint32_t v = (uint32_t)src[i] << 16 | (uint32_t)src[i + 1] << 8 | src[i + 2];
        *p++ = tbl[v >> 18 & 63]; *p++ = tbl[v >> 12 & 63];
        *p++ = tbl[v >> 6 & 63];  *p++ = tbl[v & 63];
    }
    if (i < slen) {
        uint32_t v = (uint32_t)src[i] << 16 | (i + 1 < slen ? (uint32_t)src[i + 1] << 8 : 0);
        *p++ = tbl[v >> 18 & 63]; *p++ = tbl[v >> 12 & 63];
        *p++ = (i + 1 < slen) ? tbl[v >> 6 & 63] : '=';
        *p++ = '=';
    }
    *p = 0;
    *olen = (size_t)(p - dst);
    return 0;
}

inline int mbedtls_base64_decode(unsigned char* dst, size_t dlen, size_t* olen,
                                 const unsigned char* src, size_t slen) {
    auto val = [](unsigned char c) -> int {
        if (c >= 'A' && c <= 'Z') return c - 'A';
        if (c >= 'a' && c <= 'z') return c - 'a' + 26;
        if (c >= '0' && c <= '9') return c - '0' + 52;
        if (c == '+') return 62;
        if (c == '/') return 63;
        if (c == '=') return 64;
        return 127;
    };
    size_t n = 0, j = 0;
    for (size_t i = 0; i < slen; ++i) {
        if (slen - i >= 2 && src[i] == '\r' && src[i + 1] == '\n') continue;
        if (src[i] == '\n') continue;
        if (src[i] == '=' && ++j > 2) return MBEDTLS_ERR_BASE64_INVALID_CHARACTER;
        if (src[i] > 127 || val(src[i]) == 127) return MBEDTLS_ERR_BASE64_INVALID_CHARACTER;
        if (val(src[i]) < 64 && j != 0) return MBEDTLS_ERR_BASE64_INVALID_CHARACTER;
        n++;
    }
    if (n == 0) { *olen = 0; return 0; }
    n = ((n * 6) + 7) >> 3;
    n -= j;
    if (dst == nullptr || dlen < n) { *olen = n; return MBEDTLS_ERR_BASE64_BUFFER_TOO_SMALL; }
    uint32_t acc = 0;
    int cnt = 0;
    unsigned char* p = dst;
    for (size_t i = 0; i < slen; ++i) {
        if (slen - i >= 2 && src[i] == '\r' && src[i + 1] == '\n') continue;
        if (src[i] == '\n') continue;
        int v = val(src[i]);
        acc = (acc << 6) | (uint32_t)(v & 0x3F);
        if (++cnt == 4) {
            cnt = 0;
            *p++ = (unsigned char)(acc >> 16);
            if (src[i - 1] != '=') *p++ = (unsigned char)(acc >> 8);
            if (src[i] != '=') *p++ = (unsigned char)acc;
        }
    }
    *olen = (size_t)(p - dst);
    return 0;
}
