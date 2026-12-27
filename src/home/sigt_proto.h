// Signal-test responder logic for the home node (companion.cpp), kept free
// of Arduino headers so tools/tests/home_link/test_sigt_proto.cpp runs it
// on the host. T-Deck side: lua/services/signal_test.lua.
//
// Ping data (custom_packets SIGT frame body) is "P<nonce>"; the reply is
// "R<nonce>;<rssi>;<snr x10>;<hops>" describing how this node heard the
// ping. A flood ping's reply also carries ";<path>", the hop hashes the
// ping collected as upper-case hex per hop joined with "." (the
// lua/util/hop_path.lua text form), cut to whole hops to fit.
//
// Who gets an answer:
//   direct / DM pings  admins and the owner's synced contacts, one reply
//                      per peer per kMinGapMs.
//   flood pings        admin keys only (owner + admin list), one reply per
//                      peer per kFloodMinGapMs. A flood ping makes the
//                      reply flood the whole scope, so it is not offered
//                      to contacts.
#pragma once

#include <ctype.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

namespace sigt {

constexpr uint32_t kMinGapMs = 3000;
constexpr uint32_t kFloodMinGapMs = 10000;
constexpr size_t kMaxNonce = 16;

// Copies the alphanumeric nonce at s (max kMaxNonce chars). Returns its length.
inline size_t nonce(const char* s, size_t len, char out[kMaxNonce + 1]) {
    size_t n = 0;
    while (n < len && n < kMaxNonce && isalnum((unsigned char)s[n])) {
        out[n] = s[n];
        n++;
    }
    out[n] = 0;
    return n;
}

// Rate state for one peer.
struct PeerRate {
    uint32_t lastMs = 0;       // last direct / DM reply
    uint32_t lastFloodMs = 0;  // last flood reply
};

// Decides whether a ping gets an answer and, if so, records it in `r`.
inline bool allowed(PeerRate& r, bool isAdmin, bool isContact, bool flood, uint32_t now) {
    if (flood) {
        if (!isAdmin) return false;
        if (r.lastFloodMs != 0 && now - r.lastFloodMs < kFloodMinGapMs) return false;
        r.lastFloodMs = now ? now : 1;
        return true;
    }
    if (!isAdmin && !isContact) return false;
    if (r.lastMs != 0 && now - r.lastMs < kMinGapMs) return false;
    r.lastMs = now ? now : 1;
    return true;
}

// Writes the reply body for `nonceStr`. `path` (pathLen bytes, hashSize
// bytes per hop) is appended only when `withPath`. Returns the length, or
// 0 when even the base reply does not fit in `cap`.
inline size_t replyBody(const char* nonceStr, int rssi, int snr10, unsigned hops,
                        const uint8_t* path, size_t pathLen, uint8_t hashSize, bool withPath,
                        char* out, size_t cap) {
    int n = snprintf(out, cap, "R%s;%d;%d;%u", nonceStr, rssi, snr10, hops);
    if (n <= 0 || (size_t)n >= cap) return 0;
    size_t len = (size_t)n;
    if (!withPath) return len;
    if (len + 1 >= cap) return len;
    out[len++] = ';';
    if (hashSize < 1 || hashSize > 3) hashSize = 1;
    static const char kHex[] = "0123456789ABCDEF";
    for (size_t i = 0; path && i + hashSize <= pathLen; i += hashSize) {
        size_t need = (i ? 1 : 0) + 2u * hashSize;
        if (len + need >= cap) break;  // keep whole hops only, plus the NUL
        if (i) out[len++] = '.';
        for (uint8_t b = 0; b < hashSize; b++) {
            out[len++] = kHex[path[i + b] >> 4];
            out[len++] = kHex[path[i + b] & 0x0F];
        }
    }
    out[len] = 0;
    return len;
}

}  // namespace sigt
