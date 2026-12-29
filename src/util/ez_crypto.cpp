#include "ez_crypto.h"

#include <cstring>

#include <freertos/FreeRTOS.h>
#include <freertos/task.h>

#include "pbkdf2_sha256.h"

#include <soc/soc_caps.h>
#if SOC_SHA_SUPPORT_RESUME
#include <sha/sha_core.h>
#include <mbedtls/platform_util.h>
#define EZ_PBKDF2_HW 1
#endif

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
    // Volatile so the compiler cannot drop the wipe of keystream bytes.
    for (volatile uint8_t* p = stream; p < stream + sizeof(stream); p++) *p = 0;
    for (volatile uint8_t* p = counter; p < counter + sizeof(counter); p++) *p = 0;
    return ok;
}

#if EZ_PBKDF2_HW
// PBKDF2 iterations on the SHA peripheral. Each iteration is two
// compressions that start from a cached HMAC midstate, which the engine
// supports by writing its H registers (SOC_SHA_SUPPORT_RESUME). The
// engine is held for one chunk (2048 iterations, a few ms) and then
// released so AES/SHA users on other tasks (WiFi, TLS) can get in.
// The engine's digest registers hold the digest bytes in output order,
// i.e. big-endian words; the PBKDF2 core uses host-order words.
static void pbkdf2IterateHw(const uint32_t inner[8], const uint32_t outer[8],
                            uint32_t u[8], uint32_t acc[8], uint32_t count, void*) {
    uint32_t in_be[8], out_be[8];
    uint32_t msg[16] = {0};   // [u as bytes][0x80][zeros][bit length 768]
    uint32_t a[8];
    for (int i = 0; i < 8; i++) {
        in_be[i] = __builtin_bswap32(inner[i]);
        out_be[i] = __builtin_bswap32(outer[i]);
        msg[i] = __builtin_bswap32(u[i]);
        a[i] = __builtin_bswap32(acc[i]);
    }
    msg[8] = __builtin_bswap32(0x80000000u);
    msg[15] = __builtin_bswap32((64 + 32) * 8);

    esp_sha_acquire_hardware();
    esp_sha_set_mode(SHA2_256);
    for (uint32_t it = 0; it < count; it++) {
        esp_sha_write_digest_state(SHA2_256, in_be);
        esp_sha_block(SHA2_256, msg, false);
        esp_sha_read_digest_state(SHA2_256, msg);
        esp_sha_write_digest_state(SHA2_256, out_be);
        esp_sha_block(SHA2_256, msg, false);
        esp_sha_read_digest_state(SHA2_256, msg);
        for (int i = 0; i < 8; i++) a[i] ^= msg[i];
    }
    esp_sha_release_hardware();

    for (int i = 0; i < 8; i++) {
        u[i] = __builtin_bswap32(msg[i]);
        acc[i] = __builtin_bswap32(a[i]);
    }
    mbedtls_platform_zeroize(in_be, sizeof in_be);
    mbedtls_platform_zeroize(out_be, sizeof out_be);
    mbedtls_platform_zeroize(msg, sizeof msg);
    mbedtls_platform_zeroize(a, sizeof a);
}
#endif

// Gives other tasks on this core a tick between 2048-iteration chunks so
// a 100k-iteration derivation never starves them.
static bool pbkdf2Yield(uint32_t, uint32_t, void*) {
    vTaskDelay(1);
    return true;
}

bool pbkdf2Sha256(const uint8_t* pw, size_t pwLen, const uint8_t* salt, size_t saltLen,
                  uint32_t iterations, uint8_t* out, size_t outLen) {
    // Not PSA_ALG_PBKDF2_HMAC: see pbkdf2_sha256.h for why and for timings.
#if EZ_PBKDF2_HW
    Pbkdf2Iterate iterate = pbkdf2IterateHw;
#else
    Pbkdf2Iterate iterate = nullptr;
#endif
    return pbkdf2Sha256Soft(pw, pwLen, salt, saltLen, iterations, out, outLen,
                            pbkdf2Yield, nullptr, 2048, iterate, nullptr);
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
