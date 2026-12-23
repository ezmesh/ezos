// OpenSSL implementation of the ezcrypto free functions (util/ez_crypto.h),
// so code that calls them builds and runs on the host with real results.
// Used by the history tests and by the host binding tests
// (tools/tests/bindings).
#include "util/ez_crypto.h"
#include <openssl/evp.h>
#include <openssl/hmac.h>

namespace ezcrypto {

bool init() { return true; }

bool sha256(const uint8_t* data, size_t len, uint8_t out[32]) {
    unsigned int n = 0;
    return EVP_Digest(data, len, out, &n, EVP_sha256(), nullptr) && n == 32;
}

bool sha512(const uint8_t* data, size_t len, uint8_t out[64]) {
    unsigned int n = 0;
    return EVP_Digest(data, len, out, &n, EVP_sha512(), nullptr) && n == 64;
}

static bool aes128Ecb(bool encrypt, const uint8_t key[16], const uint8_t* in, uint8_t* out,
                      size_t len) {
    if (len % 16) return false;
    EVP_CIPHER_CTX* c = EVP_CIPHER_CTX_new();
    int n = 0, tail = 0;
    bool ok = c && EVP_CipherInit_ex(c, EVP_aes_128_ecb(), nullptr, key, nullptr, encrypt ? 1 : 0)
        && EVP_CIPHER_CTX_set_padding(c, 0)
        && (len == 0 || EVP_CipherUpdate(c, out, &n, in, (int)len))
        && EVP_CipherFinal_ex(c, out + n, &tail);
    EVP_CIPHER_CTX_free(c);
    return ok;
}

bool aes128EcbEncrypt(const uint8_t key[16], const uint8_t* in, uint8_t* out, size_t len) {
    return aes128Ecb(true, key, in, out, len);
}

bool aes128EcbDecrypt(const uint8_t key[16], const uint8_t* in, uint8_t* out, size_t len) {
    return aes128Ecb(false, key, in, out, len);
}

bool pbkdf2Sha256(const uint8_t* pw, size_t pwLen, const uint8_t* salt, size_t saltLen,
                  uint32_t iterations, uint8_t* out, size_t outLen) {
    if (iterations == 0) return false;
    return PKCS5_PBKDF2_HMAC((const char*)pw, (int)pwLen, salt, (int)saltLen, (int)iterations,
                             EVP_sha256(), (int)outLen, out) == 1;
}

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
