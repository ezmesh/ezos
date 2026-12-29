// Not exercised by the identity storage test; every call fails.
#pragma once
#include <cstddef>
#include <cstdint>
typedef struct { int unused; } mbedtls_mpi;
inline void mbedtls_mpi_init(mbedtls_mpi*) {}
inline void mbedtls_mpi_free(mbedtls_mpi*) {}
inline int mbedtls_mpi_lset(mbedtls_mpi*, int) { return -1; }
inline int mbedtls_mpi_shift_l(mbedtls_mpi*, size_t) { return -1; }
inline int mbedtls_mpi_sub_int(mbedtls_mpi*, const mbedtls_mpi*, int) { return -1; }
inline int mbedtls_mpi_add_mpi(mbedtls_mpi*, const mbedtls_mpi*, const mbedtls_mpi*) { return -1; }
inline int mbedtls_mpi_sub_mpi(mbedtls_mpi*, const mbedtls_mpi*, const mbedtls_mpi*) { return -1; }
inline int mbedtls_mpi_mul_mpi(mbedtls_mpi*, const mbedtls_mpi*, const mbedtls_mpi*) { return -1; }
inline int mbedtls_mpi_mod_mpi(mbedtls_mpi*, const mbedtls_mpi*, const mbedtls_mpi*) { return -1; }
inline int mbedtls_mpi_inv_mod(mbedtls_mpi*, const mbedtls_mpi*, const mbedtls_mpi*) { return -1; }
inline int mbedtls_mpi_read_binary(mbedtls_mpi*, const unsigned char*, size_t) { return -1; }
inline int mbedtls_mpi_write_binary(const mbedtls_mpi*, unsigned char*, size_t) { return -1; }
