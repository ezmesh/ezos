#include "ez_crypto.h"

#include <cstring>

namespace ezcrypto {

bool init() {
    return psa_crypto_init() == PSA_SUCCESS;
}

// Import raw key bytes into a volatile PSA key slot. Returns 0 on failure.
static psa_key_id_t importKey(psa_key_type_t type, psa_algorithm_t alg,
                              psa_key_usage_t usage, const uint8_t* key, size_t keyLen) {
    if (!init()) return 0;
    psa_key_attributes_t attr = PSA_KEY_ATTRIBUTES_INIT;
    psa_set_key_type(&attr, type);
    psa_set_key_algorithm(&attr, alg);
    psa_set_key_usage_flags(&attr, usage);
    psa_key_id_t id = 0;
    if (psa_import_key(&attr, key, keyLen, &id) != PSA_SUCCESS) id = 0;
    psa_reset_key_attributes(&attr);
    return id;
}

static bool hash(psa_algorithm_t alg, const uint8_t* data, size_t len,
                 uint8_t* out, size_t outSize) {
    if (!init()) return false;
    size_t outLen = 0;
    return psa_hash_compute(alg, data, len, out, outSize, &outLen) == PSA_SUCCESS &&
           outLen == outSize;
}

bool sha256(const uint8_t* data, size_t len, uint8_t out[32]) {
    return hash(PSA_ALG_SHA_256, data, len, out, 32);
}

bool sha512(const uint8_t* data, size_t len, uint8_t out[64]) {
    return hash(PSA_ALG_SHA_512, data, len, out, 64);
}

bool hmacSha256(const uint8_t* key, size_t keyLen,
                const uint8_t* data, size_t len, uint8_t out[32]) {
    const psa_algorithm_t alg = PSA_ALG_HMAC(PSA_ALG_SHA_256);
    // PSA rejects zero-length HMAC keys; HMAC pads the key with zeros to the
    // block size anyway, so one zero byte is the same key.
    static const uint8_t kZero = 0;
    if (keyLen == 0) { key = &kZero; keyLen = 1; }
    psa_key_id_t id = importKey(PSA_KEY_TYPE_HMAC, alg, PSA_KEY_USAGE_SIGN_MESSAGE, key, keyLen);
    if (!id) return false;
    size_t macLen = 0;
    psa_status_t st = psa_mac_compute(id, alg, data, len, out, 32, &macLen);
    psa_destroy_key(id);
    return st == PSA_SUCCESS && macLen == 32;
}

static bool ecb(psa_key_id_t id, bool enc, const uint8_t* in, uint8_t* out, size_t len) {
    if (len % 16 != 0) return false;
    if (len == 0) return true;
    size_t outLen = 0;
    psa_status_t st = enc
        ? psa_cipher_encrypt(id, PSA_ALG_ECB_NO_PADDING, in, len, out, len, &outLen)
        : psa_cipher_decrypt(id, PSA_ALG_ECB_NO_PADDING, in, len, out, len, &outLen);
    return st == PSA_SUCCESS && outLen == len;
}

Aes128Key::Aes128Key(const uint8_t key[16]) {
    _id = importKey(PSA_KEY_TYPE_AES, PSA_ALG_ECB_NO_PADDING,
                    PSA_KEY_USAGE_ENCRYPT | PSA_KEY_USAGE_DECRYPT, key, 16);
}

Aes128Key::~Aes128Key() {
    if (_id) psa_destroy_key(_id);
}

bool Aes128Key::encrypt(const uint8_t* in, uint8_t* out, size_t len) const {
    return _id && ecb(_id, true, in, out, len);
}

bool Aes128Key::decrypt(const uint8_t* in, uint8_t* out, size_t len) const {
    return _id && ecb(_id, false, in, out, len);
}

bool aes128EcbEncrypt(const uint8_t key[16], const uint8_t* in, uint8_t* out, size_t len) {
    Aes128Key k(key);
    return k.encrypt(in, out, len);
}

bool aes128EcbDecrypt(const uint8_t key[16], const uint8_t* in, uint8_t* out, size_t len) {
    Aes128Key k(key);
    return k.decrypt(in, out, len);
}

bool aesCtr(const uint8_t* key, size_t keyLen, const uint8_t iv[16],
            const uint8_t* in, uint8_t* out, size_t len) {
    if (keyLen != 16 && keyLen != 32) return false;
    // Built on single-block ECB, which every PSA configuration we ship
    // has, rather than PSA_ALG_CTR, which the prebuilt core may leave out.
    psa_key_id_t id = importKey(PSA_KEY_TYPE_AES, PSA_ALG_ECB_NO_PADDING,
                                PSA_KEY_USAGE_ENCRYPT, key, keyLen);
    if (!id) return false;
    uint8_t counter[16];
    uint8_t stream[16];
    memcpy(counter, iv, 16);
    bool ok = true;
    for (size_t off = 0; off < len && ok; off += 16) {
        ok = ecb(id, true, counter, stream, 16);
        size_t n = len - off < 16 ? len - off : 16;
        for (size_t i = 0; i < n; i++) out[off + i] = in[off + i] ^ stream[i];
        for (int i = 15; i >= 12; i--) {
            if (++counter[i] != 0) break;
        }
    }
    psa_destroy_key(id);
    return ok;
}

bool pbkdf2Sha256(const uint8_t* pw, size_t pwLen, const uint8_t* salt, size_t saltLen,
                  uint32_t iterations, uint8_t* out, size_t outLen) {
    if (!init()) return false;
    psa_key_derivation_operation_t op = PSA_KEY_DERIVATION_OPERATION_INIT;
    bool ok =
        psa_key_derivation_setup(&op, PSA_ALG_PBKDF2_HMAC(PSA_ALG_SHA_256)) == PSA_SUCCESS &&
        psa_key_derivation_input_integer(&op, PSA_KEY_DERIVATION_INPUT_COST, iterations) == PSA_SUCCESS &&
        psa_key_derivation_input_bytes(&op, PSA_KEY_DERIVATION_INPUT_SALT, salt, saltLen) == PSA_SUCCESS &&
        psa_key_derivation_input_bytes(&op, PSA_KEY_DERIVATION_INPUT_PASSWORD, pw, pwLen) == PSA_SUCCESS &&
        psa_key_derivation_output_bytes(&op, out, outLen) == PSA_SUCCESS;
    psa_key_derivation_abort(&op);
    return ok;
}

static psa_key_id_t gcmKey(const uint8_t* key, size_t keyLen, psa_key_usage_t usage) {
    if (keyLen != 16 && keyLen != 24 && keyLen != 32) return 0;
    return importKey(PSA_KEY_TYPE_AES, PSA_ALG_GCM, usage, key, keyLen);
}

bool aesGcmEncrypt(const uint8_t* key, size_t keyLen, const uint8_t* nonce, size_t nonceLen,
                   const uint8_t* aad, size_t aadLen, const uint8_t* pt, size_t ptLen,
                   uint8_t* out) {
    psa_key_id_t id = gcmKey(key, keyLen, PSA_KEY_USAGE_ENCRYPT);
    if (!id) return false;
    size_t outLen = 0;
    psa_status_t st = psa_aead_encrypt(id, PSA_ALG_GCM, nonce, nonceLen, aad, aadLen,
                                       pt, ptLen, out, ptLen + 16, &outLen);
    psa_destroy_key(id);
    return st == PSA_SUCCESS && outLen == ptLen + 16;
}

bool aesGcmDecrypt(const uint8_t* key, size_t keyLen, const uint8_t* nonce, size_t nonceLen,
                   const uint8_t* aad, size_t aadLen, const uint8_t* ctAndTag, size_t ctLen,
                   uint8_t* out) {
    if (ctLen < 16) return false;
    psa_key_id_t id = gcmKey(key, keyLen, PSA_KEY_USAGE_DECRYPT);
    if (!id) return false;
    size_t outLen = 0;
    psa_status_t st = psa_aead_decrypt(id, PSA_ALG_GCM, nonce, nonceLen, aad, aadLen,
                                       ctAndTag, ctLen, out, ctLen - 16, &outLen);
    psa_destroy_key(id);
    return st == PSA_SUCCESS && outLen == ctLen - 16;
}

bool aesCcm8(bool encrypt, const uint8_t* key, size_t keyLen, const uint8_t* nonce,
             size_t nonceLen, const uint8_t* in, size_t len, uint8_t* out, uint8_t tag[8]) {
    constexpr psa_algorithm_t kAlg = PSA_ALG_AEAD_WITH_SHORTENED_TAG(PSA_ALG_CCM, 8);
    if ((keyLen != 16 && keyLen != 24 && keyLen != 32) || len > 256) return false;
    psa_key_id_t id = importKey(PSA_KEY_TYPE_AES, kAlg,
                                encrypt ? PSA_KEY_USAGE_ENCRYPT : PSA_KEY_USAGE_DECRYPT, key, keyLen);
    if (!id) return false;
    // PSA keeps ciphertext and tag contiguous; the caller's layout may not.
    uint8_t buf[256 + 8];
    size_t outLen = 0;
    psa_status_t st;
    if (encrypt) {
        st = psa_aead_encrypt(id, kAlg, nonce, nonceLen, nullptr, 0, in, len, buf, len + 8, &outLen);
        if (st == PSA_SUCCESS && outLen == len + 8) {
            memcpy(out, buf, len);
            memcpy(tag, buf + len, 8);
        }
    } else {
        memcpy(buf, in, len);
        memcpy(buf + len, tag, 8);
        st = psa_aead_decrypt(id, kAlg, nonce, nonceLen, nullptr, 0, buf, len + 8, out, len, &outLen);
        if (st == PSA_SUCCESS && outLen != len) st = PSA_ERROR_GENERIC_ERROR;
    }
    psa_destroy_key(id);
    // Volatile so the compiler cannot drop the wipe of plaintext bytes.
    for (volatile uint8_t* p = buf; p < buf + sizeof(buf); p++) *p = 0;
    return st == PSA_SUCCESS && (encrypt ? outLen == len + 8 : true);
}

Sha256::Sha256() : _op(PSA_HASH_OPERATION_INIT) {}

Sha256::~Sha256() { abort(); }

void Sha256::begin() {
    abort();
    init();
    psa_hash_setup(&_op, PSA_ALG_SHA_256);
}

void Sha256::update(const uint8_t* data, size_t len) {
    psa_hash_update(&_op, data, len);
}

bool Sha256::finish(uint8_t out[32]) {
    size_t len = 0;
    return psa_hash_finish(&_op, out, 32, &len) == PSA_SUCCESS && len == 32;
}

void Sha256::abort() {
    psa_hash_abort(&_op);
}

bool Sha256::copyFrom(const Sha256& other) {
    abort();
    _op = PSA_HASH_OPERATION_INIT;
    return psa_hash_clone(&other._op, &_op) == PSA_SUCCESS;
}

}  // namespace ezcrypto
