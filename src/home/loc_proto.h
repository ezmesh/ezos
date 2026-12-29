// Parsing and formatting for the home node's `loc` command: the
// position advertised in ADVERTs (NVS namespace "lua_storage", keys
// adv_home_lat / adv_home_lon as decimal-e6 strings, read by
// readBroadcastHome() in src/mesh/meshcore.cpp). Kept free of Arduino
// headers so tools/tests/home_link can test it on the host.
#pragma once

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

namespace homeloc {

// Parse a decimal degree string ("52.34", "-4.9", "5") into degrees *
// 1e6. At most 6 fractional digits; no exponent, no trailing junk.
// `limit_deg` is 90 for latitude, 180 for longitude. The precision the
// user types is the precision advertised, so "52.34" stays coarse.
inline bool parseCoord(const char* s, int limit_deg, int32_t& out_e6) {
    if (!s || !*s) return false;
    bool neg = false;
    if (*s == '-' || *s == '+') { neg = *s == '-'; s++; }
    int64_t whole = 0;
    int digits = 0;
    while (*s >= '0' && *s <= '9') {
        whole = whole * 10 + (*s++ - '0');
        if (++digits > 3) return false;
    }
    int64_t frac = 0;
    int fdigits = 0;
    if (*s == '.') {
        s++;
        while (*s >= '0' && *s <= '9') {
            if (++fdigits > 6) return false;
            frac = frac * 10 + (*s++ - '0');
        }
    }
    if (*s != '\0' || (digits == 0 && fdigits == 0)) return false;
    for (int i = fdigits; i < 6; i++) frac *= 10;
    int64_t v = whole * 1000000 + frac;
    if (v > (int64_t)limit_deg * 1000000) return false;
    out_e6 = (int32_t)(neg ? -v : v);
    return true;
}

// Parse a stored decimal-e6 string the way readBroadcastHome() does.
inline bool parseStoredE6(const char* s, int limit_deg, int32_t& out_e6) {
    if (!s || !*s) return false;
    char* end = nullptr;
    long v = strtol(s, &end, 10);
    if (end == s) return false;
    if (v < -(long)limit_deg * 1000000L || v > (long)limit_deg * 1000000L) return false;
    out_e6 = (int32_t)v;
    return true;
}

// Format degrees * 1e6 rounded to 2 decimals (about 1 km). The `loc`
// reply never shows more, so logs and admin transcripts stay coarse.
inline void format2(int32_t e6, char* buf, size_t cap) {
    int64_t v = e6;
    bool neg = v < 0;
    if (neg) v = -v;
    int64_t hundredths = (v + 5000) / 10000;
    if (hundredths == 0) neg = false;
    snprintf(buf, cap, "%s%lld.%02lld", neg ? "-" : "", (long long)(hundredths / 100),
             (long long)(hundredths % 100));
}

}  // namespace homeloc
