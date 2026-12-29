// OpenSSL implementation of the Ed25519 shim (shims/Ed25519.h).
#include <Ed25519.h>
#include <openssl/evp.h>

bool Ed25519::verify(const uint8_t signature[64], const uint8_t publicKey[32],
                     const void* message, size_t len) {
    EVP_PKEY* key = EVP_PKEY_new_raw_public_key(EVP_PKEY_ED25519, nullptr, publicKey, 32);
    if (!key) return false;
    EVP_MD_CTX* ctx = EVP_MD_CTX_new();
    bool ok = ctx && EVP_DigestVerifyInit(ctx, nullptr, nullptr, nullptr, key) == 1
        && EVP_DigestVerify(ctx, signature, 64, static_cast<const unsigned char*>(message), len) == 1;
    EVP_MD_CTX_free(ctx);
    EVP_PKEY_free(key);
    return ok;
}
