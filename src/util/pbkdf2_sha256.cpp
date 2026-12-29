#include "pbkdf2_sha256.h"

#include <cstring>

namespace ezcrypto {
namespace {

const uint32_t K[64] = {
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
};

const uint32_t IV[8] = {
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
    0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
};

inline uint32_t rotr(uint32_t x, int n) { return (x >> n) | (x << (32 - n)); }

// One SHA-256 compression of the 16-word big-endian block into st. w is
// caller-owned scratch for the message schedule, wiped by the caller.
void compress(uint32_t st[8], const uint32_t block[16], uint32_t w[64]) {
    for (int i = 0; i < 16; i++) w[i] = block[i];
    for (int i = 16; i < 64; i++) {
        uint32_t s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3);
        uint32_t s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10);
        w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
    uint32_t a = st[0], b = st[1], c = st[2], d = st[3];
    uint32_t e = st[4], f = st[5], g = st[6], h = st[7];
    for (int i = 0; i < 64; i++) {
        uint32_t t1 = h + (rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)) + ((e & f) ^ (~e & g)) + K[i] + w[i];
        uint32_t t2 = (rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)) + ((a & b) ^ (a & c) ^ (b & c));
        h = g; g = f; f = e; e = d + t1;
        d = c; c = b; b = a; a = t1 + t2;
    }
    st[0] += a; st[1] += b; st[2] += c; st[3] += d;
    st[4] += e; st[5] += f; st[6] += g; st[7] += h;
}

void wipe(void* p, size_t n) {
    volatile uint8_t* v = static_cast<volatile uint8_t*>(p);
    while (n--) *v++ = 0;
}

inline uint32_t load_be(const uint8_t* p) {
    return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
}

// Minimal streaming SHA-256, used for the key/salt parts whose length is
// arbitrary. The hot loop bypasses it and calls compress() directly.
struct Sha {
    uint32_t st[8];
    uint8_t buf[64];
    size_t n;
    uint64_t total;

    void init() { memcpy(st, IV, sizeof st); n = 0; total = 0; }
    void block(const uint8_t* p) {
        uint32_t w[16], sched[64];
        for (int i = 0; i < 16; i++) w[i] = load_be(p + 4 * i);
        compress(st, w, sched);
        wipe(sched, sizeof sched);
        wipe(w, sizeof w);
    }
    void update(const uint8_t* p, size_t len) {
        total += len;
        while (len) {
            size_t k = 64 - n < len ? 64 - n : len;
            memcpy(buf + n, p, k);
            n += k; p += k; len -= k;
            if (n == 64) { block(buf); n = 0; }
        }
    }
    void final(uint8_t out[32]) {
        uint64_t bits = total * 8;
        uint8_t pad = 0x80;
        update(&pad, 1);
        uint8_t z = 0;
        while (n != 56) update(&z, 1);
        uint8_t lenb[8];
        for (int i = 0; i < 8; i++) lenb[i] = (uint8_t)(bits >> (56 - 8 * i));
        update(lenb, 8);
        for (int i = 0; i < 8; i++) {
            out[4 * i] = st[i] >> 24; out[4 * i + 1] = st[i] >> 16;
            out[4 * i + 2] = st[i] >> 8; out[4 * i + 3] = st[i];
        }
    }
};

}  // namespace

void pbkdf2IterateSoft(const uint32_t inner[8], const uint32_t outer[8],
                       uint32_t u[8], uint32_t acc[8], uint32_t count, void*) {
    // One-block message for a 32-byte input after the 64-byte HMAC pad
    // block: [32 data bytes][0x80][zeros][bit length = 768].
    uint32_t msg[16] = {0};
    uint32_t st[8];
    uint32_t sched[64];
    msg[8] = 0x80000000u;
    msg[15] = (64 + 32) * 8;
    for (uint32_t it = 0; it < count; it++) {
        for (int i = 0; i < 8; i++) msg[i] = u[i];
        memcpy(st, inner, sizeof st);
        compress(st, msg, sched);
        for (int i = 0; i < 8; i++) msg[i] = st[i];
        memcpy(u, outer, 8 * sizeof(uint32_t));
        compress(u, msg, sched);
        for (int i = 0; i < 8; i++) acc[i] ^= u[i];
    }
    wipe(msg, sizeof msg); wipe(st, sizeof st); wipe(sched, sizeof sched);
}

bool pbkdf2Sha256Soft(const uint8_t* pw, size_t pwLen,
                      const uint8_t* salt, size_t saltLen,
                      uint32_t iterations, uint8_t* out, size_t outLen,
                      Pbkdf2Progress progress, void* ctx, uint32_t progressEvery,
                      Pbkdf2Iterate iterate, void* iterCtx) {
    if (iterations < 1 || outLen == 0) return false;
    if (progressEvery == 0) progressEvery = 1;
    if (!iterate) iterate = pbkdf2IterateSoft;

    // HMAC key: hashed if longer than the block, then zero-padded.
    uint8_t key[64] = {0};
    if (pwLen > 64) {
        Sha s; s.init(); s.update(pw, pwLen); s.final(key);
        wipe(&s, sizeof s);
    } else if (pwLen) {
        memcpy(key, pw, pwLen);
    }

    // Midstates after absorbing (key ^ ipad) and (key ^ opad).
    Sha inner, outer;
    uint8_t pad[64];
    for (int i = 0; i < 64; i++) pad[i] = key[i] ^ 0x36;
    inner.init(); inner.update(pad, 64);
    for (int i = 0; i < 64; i++) pad[i] = key[i] ^ 0x5c;
    outer.init(); outer.update(pad, 64);
    wipe(pad, sizeof pad);
    wipe(key, sizeof key);

    const uint32_t blocks = (uint32_t)((outLen + 31) / 32);
    const uint32_t total = iterations * blocks;  // progress only; may wrap harmlessly
    uint32_t done = 0;
    bool ok = true;
    uint32_t u[8];
    uint32_t acc[8];

    for (uint32_t blk = 1; blk <= blocks && ok; blk++) {
        // U1 = HMAC(P, S || INT(blk)), via the streaming path.
        uint8_t ctr[4] = { (uint8_t)(blk >> 24), (uint8_t)(blk >> 16),
                           (uint8_t)(blk >> 8), (uint8_t)blk };
        uint8_t ih[32];
        Sha s = inner; s.update(salt, saltLen); s.update(ctr, 4); s.final(ih);
        Sha o = outer; o.update(ih, 32);
        uint8_t u1[32];
        o.final(u1);
        for (int i = 0; i < 8; i++) { u[i] = load_be(u1 + 4 * i); acc[i] = u[i]; }
        wipe(ih, sizeof ih); wipe(u1, sizeof u1);
        wipe(&s, sizeof s); wipe(&o, sizeof o);
        done++;

        // U2..Uc in chunks, reporting progress between chunks.
        uint32_t left = iterations - 1;
        while (left) {
            uint32_t n = left < progressEvery ? left : progressEvery;
            iterate(inner.st, outer.st, u, acc, n, iterCtx);
            left -= n;
            done += n;
            if (progress && !progress(done, total, ctx)) { ok = false; break; }
        }
        if (!ok) break;

        size_t off = (size_t)(blk - 1) * 32;
        size_t n = outLen - off < 32 ? outLen - off : 32;
        for (size_t i = 0; i < n; i++) out[off + i] = (uint8_t)(acc[i / 4] >> (24 - 8 * (i % 4)));
    }

    wipe(&inner, sizeof inner); wipe(&outer, sizeof outer);
    wipe(u, sizeof u); wipe(acc, sizeof acc);
    if (!ok) wipe(out, outLen);
    return ok;
}

}  // namespace ezcrypto
