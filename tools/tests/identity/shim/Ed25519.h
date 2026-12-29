// Host Ed25519 with the rweather/Crypto interface, backed by OpenSSL.
// The private key is the 32-byte seed (rweather convention).
#pragma once
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <openssl/evp.h>
#include <openssl/rand.h>
class Ed25519 {
public:
    static void generatePrivateKey(uint8_t priv[32]) { RAND_bytes(priv, 32); }
    static void derivePublicKey(uint8_t pub[32], const uint8_t priv[32]) {
        EVP_PKEY* k = EVP_PKEY_new_raw_private_key(EVP_PKEY_ED25519, nullptr, priv, 32);
        size_t n = 32;
        EVP_PKEY_get_raw_public_key(k, pub, &n);
        EVP_PKEY_free(k);
    }
    static void sign(uint8_t sig[64], const uint8_t priv[32], const uint8_t[32],
                     const void* msg, size_t len) {
        EVP_PKEY* k = EVP_PKEY_new_raw_private_key(EVP_PKEY_ED25519, nullptr, priv, 32);
        EVP_MD_CTX* c = EVP_MD_CTX_new();
        size_t n = 64;
        EVP_DigestSignInit(c, nullptr, nullptr, nullptr, k);
        EVP_DigestSign(c, sig, &n, static_cast<const uint8_t*>(msg), len);
        EVP_MD_CTX_free(c);
        EVP_PKEY_free(k);
    }
    static bool verify(const uint8_t sig[64], const uint8_t pub[32], const void* msg, size_t len) {
        EVP_PKEY* k = EVP_PKEY_new_raw_public_key(EVP_PKEY_ED25519, nullptr, pub, 32);
        EVP_MD_CTX* c = EVP_MD_CTX_new();
        EVP_DigestVerifyInit(c, nullptr, nullptr, nullptr, k);
        bool ok = EVP_DigestVerify(c, sig, 64, static_cast<const uint8_t*>(msg), len) == 1;
        EVP_MD_CTX_free(c);
        EVP_PKEY_free(k);
        return ok;
    }
};
