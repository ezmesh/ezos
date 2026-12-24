// Symmetric crypto primitives used across the firmware, on top of the PSA
// Crypto API.
//
// mbedtls 4 (ESP-IDF 6 / Arduino-ESP32 4.x) removed the legacy
// mbedtls_aes_* / mbedtls_sha256_* / mbedtls_md_* / mbedtls_gcm_* /
// mbedtls_pkcs5_* entry points; PSA is the only public interface left.
// PSA is also present in mbedtls 3.6 (ESP-IDF 5), so routing every caller
// through this header lets the same code build on both cores. On the
// ESP32-S3 the PSA calls still end up on the hardware AES / SHA blocks.
//
// All functions return true on success. Output buffers are caller-owned.
#pragma once

#include <cstddef>
#include <cstdint>
#include <psa/crypto.h>

namespace ezcrypto {

// Initialise the PSA core. Idempotent; call once early in setup() so the
// first crypto call from a worker task does not race the main task.
bool init();

bool sha256(const uint8_t* data, size_t len, uint8_t out[32]);
bool sha512(const uint8_t* data, size_t len, uint8_t out[64]);
bool hmacSha256(const uint8_t* key, size_t keyLen,
                const uint8_t* data, size_t len, uint8_t out[32]);

// AES-128-ECB over len bytes (must be a multiple of 16). in and out may
// alias.
bool aes128EcbEncrypt(const uint8_t key[16], const uint8_t* in, uint8_t* out, size_t len);
bool aes128EcbDecrypt(const uint8_t key[16], const uint8_t* in, uint8_t* out, size_t len);

// AES-CTR with a 16 or 32-byte key. iv is the full 16-byte counter block;
// its last 4 bytes are the big-endian block counter and the only part
// that is incremented (the layout Meshtastic uses). in and out may alias.
bool aesCtr(const uint8_t* key, size_t keyLen, const uint8_t iv[16],
            const uint8_t* in, uint8_t* out, size_t len);

// PBKDF2-HMAC-SHA256.
bool pbkdf2Sha256(const uint8_t* pw, size_t pwLen, const uint8_t* salt, size_t saltLen,
                  uint32_t iterations, uint8_t* out, size_t outLen);

// AES-GCM with a 16-byte tag. key is 16/24/32 bytes. encrypt writes
// ptLen bytes of ciphertext followed by the tag (ptLen + 16 in total);
// decrypt takes that same layout and fails if the tag does not verify.
bool aesGcmEncrypt(const uint8_t* key, size_t keyLen, const uint8_t* nonce, size_t nonceLen,
                   const uint8_t* aad, size_t aadLen, const uint8_t* pt, size_t ptLen,
                   uint8_t* out);
bool aesGcmDecrypt(const uint8_t* key, size_t keyLen, const uint8_t* nonce, size_t nonceLen,
                   const uint8_t* aad, size_t aadLen, const uint8_t* ctAndTag, size_t ctLen,
                   uint8_t* out);

// AES-CCM with an 8-byte tag, no associated data (Meshtastic PKI direct
// messages: 32-byte key, 13-byte nonce). encrypt writes len bytes of
// ciphertext to out and the tag to tag; decrypt checks tag and writes
// the plaintext, false when it does not verify. len <= 256.
bool aesCcm8(bool encrypt, const uint8_t* key, size_t keyLen, const uint8_t* nonce,
             size_t nonceLen, const uint8_t* in, size_t len, uint8_t* out, uint8_t tag[8]);

// Streaming SHA-256 for inputs that arrive in chunks (OTA images).
class Sha256 {
public:
    Sha256();
    ~Sha256();
    void begin();
    void update(const uint8_t* data, size_t len);
    bool finish(uint8_t out[32]);
    void abort();
    // Replace this operation with a copy of `other`'s running state, so
    // both can continue independently (OTA resume checkpoints). Returns
    // false if the backend cannot clone; this operation is then inactive.
    bool copyFrom(const Sha256& other);
    Sha256(const Sha256&) = delete;
    Sha256& operator=(const Sha256&) = delete;
private:
    psa_hash_operation_t _op;
};

// AES-128 key held in a PSA key slot, for callers that run many ECB
// operations under one key (benchmarks). Destroys the slot on scope exit.
class Aes128Key {
public:
    explicit Aes128Key(const uint8_t key[16]);
    ~Aes128Key();
    bool valid() const { return _id != 0; }
    bool encrypt(const uint8_t* in, uint8_t* out, size_t len) const;
    bool decrypt(const uint8_t* in, uint8_t* out, size_t len) const;
    Aes128Key(const Aes128Key&) = delete;
    Aes128Key& operator=(const Aes128Key&) = delete;
private:
    psa_key_id_t _id = 0;
};

}  // namespace ezcrypto
