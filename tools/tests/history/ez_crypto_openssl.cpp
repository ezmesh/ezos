// OpenSSL implementation of the ezcrypto functions history_seal and hkdf
// use, so the pure code builds and runs on the host.
#include "util/ez_crypto.h"
#include <openssl/evp.h>
#include <openssl/hmac.h>

namespace ezcrypto {

bool hmacSha256(const uint8_t* key, size_t keyLen, const uint8_t* data, size_t len,
                uint8_t out[32]) {
    unsigned int n = 0;
    return HMAC(EVP_sha256(), key, (int)keyLen, data, len, out, &n) && n == 32;
}

static const EVP_CIPHER* gcm(size_t keyLen) {
    return keyLen == 16 ? EVP_aes_128_gcm() : keyLen == 24 ? EVP_aes_192_gcm()
         : keyLen == 32 ? EVP_aes_256_gcm() : nullptr;
}

bool aesGcmEncrypt(const uint8_t* key, size_t keyLen, const uint8_t* nonce, size_t nonceLen,
                   const uint8_t* aad, size_t aadLen, const uint8_t* pt, size_t ptLen,
                   uint8_t* out) {
    EVP_CIPHER_CTX* c = EVP_CIPHER_CTX_new();
    int n = 0;
    bool ok = c && gcm(keyLen) && EVP_EncryptInit_ex(c, gcm(keyLen), nullptr, nullptr, nullptr)
        && EVP_CIPHER_CTX_ctrl(c, EVP_CTRL_GCM_SET_IVLEN, (int)nonceLen, nullptr)
        && EVP_EncryptInit_ex(c, nullptr, nullptr, key, nonce)
        && (aadLen == 0 || EVP_EncryptUpdate(c, nullptr, &n, aad, (int)aadLen))
        && (ptLen == 0 || EVP_EncryptUpdate(c, out, &n, pt, (int)ptLen))
        && EVP_EncryptFinal_ex(c, out + ptLen, &n)
        && EVP_CIPHER_CTX_ctrl(c, EVP_CTRL_GCM_GET_TAG, 16, out + ptLen);
    EVP_CIPHER_CTX_free(c);
    return ok;
}

bool aesGcmDecrypt(const uint8_t* key, size_t keyLen, const uint8_t* nonce, size_t nonceLen,
                   const uint8_t* aad, size_t aadLen, const uint8_t* ctAndTag, size_t ctLen,
                   uint8_t* out) {
    if (ctLen < 16) return false;
    size_t len = ctLen - 16;
    EVP_CIPHER_CTX* c = EVP_CIPHER_CTX_new();
    int n = 0;
    bool ok = c && gcm(keyLen) && EVP_DecryptInit_ex(c, gcm(keyLen), nullptr, nullptr, nullptr)
        && EVP_CIPHER_CTX_ctrl(c, EVP_CTRL_GCM_SET_IVLEN, (int)nonceLen, nullptr)
        && EVP_DecryptInit_ex(c, nullptr, nullptr, key, nonce)
        && (aadLen == 0 || EVP_DecryptUpdate(c, nullptr, &n, aad, (int)aadLen))
        && (len == 0 || EVP_DecryptUpdate(c, out, &n, ctAndTag, (int)len))
        && EVP_CIPHER_CTX_ctrl(c, EVP_CTRL_GCM_SET_TAG, 16, (void*)(ctAndTag + len))
        && EVP_DecryptFinal_ex(c, out + len, &n) > 0;
    EVP_CIPHER_CTX_free(c);
    return ok;
}

}  // namespace ezcrypto
