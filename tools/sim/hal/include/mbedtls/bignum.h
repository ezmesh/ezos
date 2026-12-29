// Simulator stand-in for the part of mbedTLS bignum that
// Identity::ed25519PubKeyToX25519 uses: signed integers up to 512 bits with
// add, subtract, multiply, shift, reduction and modular inverse.
// mbedtls_mpi_inv_mod uses Fermat's little theorem, so it is only correct
// for a prime modulus (the only caller passes 2^255 - 19).
#pragma once
#include <cstdint>
#include <cstddef>
#include <cstring>

#define MBEDTLS_ERR_MPI_BAD_INPUT_DATA -0x0004
#define MBEDTLS_ERR_MPI_BUFFER_TOO_SMALL -0x0008
#define MBEDTLS_ERR_MPI_NOT_ACCEPTABLE -0x000E

struct mbedtls_mpi {
    static constexpr int N = 16;  // 32-bit limbs, least significant first
    uint32_t d[N];
    int s;                        // +1 or -1
};

namespace sim_mpi {
inline int cmpMag(const uint32_t* a, const uint32_t* b) {
    for (int i = mbedtls_mpi::N - 1; i >= 0; i--)
        if (a[i] != b[i]) return a[i] > b[i] ? 1 : -1;
    return 0;
}
inline void addMag(uint32_t* r, const uint32_t* a, const uint32_t* b) {
    uint64_t c = 0;
    for (int i = 0; i < mbedtls_mpi::N; i++) { c += (uint64_t)a[i] + b[i]; r[i] = (uint32_t)c; c >>= 32; }
}
inline void subMag(uint32_t* r, const uint32_t* a, const uint32_t* b) {  // requires a >= b
    int64_t c = 0;
    for (int i = 0; i < mbedtls_mpi::N; i++) {
        c += (int64_t)a[i] - b[i];
        r[i] = (uint32_t)c;
        c = c < 0 ? -1 : 0;
    }
}
inline bool isZero(const uint32_t* a) {
    for (int i = 0; i < mbedtls_mpi::N; i++) if (a[i]) return false;
    return true;
}
// r = |a| mod |m|, by binary long division.
inline void modMag(uint32_t* r, const uint32_t* a, const uint32_t* m) {
    uint32_t acc[mbedtls_mpi::N] = {0};
    for (int bit = mbedtls_mpi::N * 32 - 1; bit >= 0; bit--) {
        for (int i = mbedtls_mpi::N - 1; i > 0; i--) acc[i] = acc[i] << 1 | acc[i - 1] >> 31;
        acc[0] = acc[0] << 1 | ((a[bit / 32] >> (bit % 32)) & 1);
        if (cmpMag(acc, m) >= 0) subMag(acc, acc, m);
    }
    memcpy(r, acc, sizeof(acc));
}
inline void mulMag(uint32_t* r, const uint32_t* a, const uint32_t* b) {  // truncated to N limbs
    uint32_t t[mbedtls_mpi::N] = {0};
    for (int i = 0; i < mbedtls_mpi::N; i++) {
        uint64_t c = 0;
        for (int j = 0; i + j < mbedtls_mpi::N; j++) {
            c += (uint64_t)a[i] * b[j] + t[i + j];
            t[i + j] = (uint32_t)c;
            c >>= 32;
        }
    }
    memcpy(r, t, sizeof(t));
}
}  // namespace sim_mpi

inline void mbedtls_mpi_init(mbedtls_mpi* x) { memset(x->d, 0, sizeof(x->d)); x->s = 1; }
inline void mbedtls_mpi_free(mbedtls_mpi* x) { mbedtls_mpi_init(x); }
inline int mbedtls_mpi_lset(mbedtls_mpi* x, int64_t v) {
    mbedtls_mpi_init(x);
    x->s = v < 0 ? -1 : 1;
    uint64_t m = v < 0 ? (uint64_t)(-v) : (uint64_t)v;
    x->d[0] = (uint32_t)m;
    x->d[1] = (uint32_t)(m >> 32);
    return 0;
}
inline int mbedtls_mpi_shift_l(mbedtls_mpi* x, size_t n) {
    uint32_t t[mbedtls_mpi::N] = {0};
    for (int bit = 0; bit < mbedtls_mpi::N * 32; bit++) {
        if (!((x->d[bit / 32] >> (bit % 32)) & 1)) continue;
        size_t nb = bit + n;
        if (nb >= (size_t)mbedtls_mpi::N * 32) return MBEDTLS_ERR_MPI_BAD_INPUT_DATA;
        t[nb / 32] |= 1u << (nb % 32);
    }
    memcpy(x->d, t, sizeof(t));
    return 0;
}
inline int mbedtls_mpi_add_mpi(mbedtls_mpi* r, const mbedtls_mpi* a, const mbedtls_mpi* b) {
    mbedtls_mpi t;
    if (a->s == b->s) { sim_mpi::addMag(t.d, a->d, b->d); t.s = a->s; }
    else if (sim_mpi::cmpMag(a->d, b->d) >= 0) { sim_mpi::subMag(t.d, a->d, b->d); t.s = a->s; }
    else { sim_mpi::subMag(t.d, b->d, a->d); t.s = b->s; }
    if (sim_mpi::isZero(t.d)) t.s = 1;
    *r = t;
    return 0;
}
inline int mbedtls_mpi_sub_mpi(mbedtls_mpi* r, const mbedtls_mpi* a, const mbedtls_mpi* b) {
    mbedtls_mpi nb = *b;
    nb.s = -nb.s;
    return mbedtls_mpi_add_mpi(r, a, &nb);
}
inline int mbedtls_mpi_sub_int(mbedtls_mpi* r, const mbedtls_mpi* a, int64_t v) {
    mbedtls_mpi b;
    mbedtls_mpi_lset(&b, v);
    return mbedtls_mpi_sub_mpi(r, a, &b);
}
inline int mbedtls_mpi_mul_mpi(mbedtls_mpi* r, const mbedtls_mpi* a, const mbedtls_mpi* b) {
    mbedtls_mpi t;
    sim_mpi::mulMag(t.d, a->d, b->d);
    t.s = sim_mpi::isZero(t.d) ? 1 : a->s * b->s;
    *r = t;
    return 0;
}
// r = a mod m with 0 <= r < |m|, as mbedTLS defines it.
inline int mbedtls_mpi_mod_mpi(mbedtls_mpi* r, const mbedtls_mpi* a, const mbedtls_mpi* m) {
    if (sim_mpi::isZero(m->d) || m->s < 0) return MBEDTLS_ERR_MPI_NOT_ACCEPTABLE;
    mbedtls_mpi t;
    sim_mpi::modMag(t.d, a->d, m->d);
    t.s = 1;
    if (a->s < 0 && !sim_mpi::isZero(t.d)) sim_mpi::subMag(t.d, m->d, t.d);
    *r = t;
    return 0;
}
inline int mbedtls_mpi_inv_mod(mbedtls_mpi* r, const mbedtls_mpi* a, const mbedtls_mpi* p) {
    mbedtls_mpi base, e, two, acc;
    if (mbedtls_mpi_mod_mpi(&base, a, p) != 0 || sim_mpi::isZero(base.d)) return MBEDTLS_ERR_MPI_NOT_ACCEPTABLE;
    mbedtls_mpi_lset(&two, 2);
    mbedtls_mpi_sub_mpi(&e, p, &two);
    mbedtls_mpi_lset(&acc, 1);
    for (int bit = mbedtls_mpi::N * 32 - 1; bit >= 0; bit--) {
        mbedtls_mpi_mul_mpi(&acc, &acc, &acc);
        mbedtls_mpi_mod_mpi(&acc, &acc, p);
        if ((e.d[bit / 32] >> (bit % 32)) & 1) {
            mbedtls_mpi_mul_mpi(&acc, &acc, &base);
            mbedtls_mpi_mod_mpi(&acc, &acc, p);
        }
    }
    *r = acc;
    return 0;
}
inline int mbedtls_mpi_read_binary(mbedtls_mpi* x, const unsigned char* buf, size_t n) {
    if (n > (size_t)mbedtls_mpi::N * 4) return MBEDTLS_ERR_MPI_BAD_INPUT_DATA;
    mbedtls_mpi_init(x);
    for (size_t i = 0; i < n; i++) {
        size_t byte = n - 1 - i;  // big-endian input
        x->d[i / 4] |= (uint32_t)buf[byte] << (8 * (i % 4));
    }
    return 0;
}
inline int mbedtls_mpi_write_binary(const mbedtls_mpi* x, unsigned char* buf, size_t n) {
    for (size_t i = n; i < (size_t)mbedtls_mpi::N * 4; i++)
        if ((x->d[i / 4] >> (8 * (i % 4))) & 0xff) return MBEDTLS_ERR_MPI_BUFFER_TOO_SMALL;
    for (size_t i = 0; i < n; i++) {
        uint8_t v = i < (size_t)mbedtls_mpi::N * 4 ? (uint8_t)(x->d[i / 4] >> (8 * (i % 4))) : 0;
        buf[n - 1 - i] = v;
    }
    return 0;
}
