// Passphrase wrap of the identity private key (issue #118): the `id_wrap`
// blob codec, and the hooks through which the wrap ceremony reaches the
// Meshtastic X25519 key. The ceremony itself is implemented as Identity
// member functions in identity_wrap.cpp.
//
// Blob format (all multi-byte fields little-endian):
//   [magic:4 "EZL1"][version:1][kdf:1 = 1 PBKDF2-SHA256][iters:4]
//   [salt_len:1][salt][nonce_len:1][nonce][ct_len:2][ct]
// KEK = PBKDF2-SHA256(passphrase, salt, iters, 32); ct is
// AES-256-GCM(KEK, nonce, payload, aad = Ed25519 public key) followed by
// the 16-byte tag.
// Payload: version 2 = [ed25519 priv:64][meshtastic x25519 priv:32], the
// second key optional (64 bytes means none). Version 1 = the Ed25519 key
// only; its Meshtastic key, if any, is still plaintext in NVS. Unlock
// migrates a blob without a Meshtastic key to v2 under the same
// passphrase. New blobs are always v2 with a 16-byte salt and 12-byte
// nonce. Readers accept trailing bytes after ct, as the earlier Lua
// reader did.
#pragma once

#include <cstddef>
#include <cstdint>

// Access to the Meshtastic key for the wrap ceremony. Provided by
// meshtastic_bindings.cpp on the device and by fakes in host tests.
struct IdWrapKeyHooks {
    // Key to seal into a new blob: the one in use, the plaintext NVS one,
    // or a fresh RAM-only one on a wrapped device. False when refused
    // (locked, or the key already came from the blob).
    bool (*keyForWrap)(uint8_t out[32]);
    // Use a key decrypted from the blob (RAM only).
    bool (*loadFromWrap)(const uint8_t key[32]);
    // Delete the plaintext NVS copy once the blob holds the key.
    bool (*deletePlain)();
    // Store the key in plaintext again (passphrase removal).
    bool (*writePlain)(const uint8_t key[32]);
    // True when a plaintext NVS copy exists.
    bool (*hasPlain)();
};

// The device's hooks, defined in src/lua/bindings/meshtastic_bindings.cpp.
const IdWrapKeyHooks* meshtasticWrapHooks();

namespace idwrap {

constexpr uint8_t kMagic[4] = {'E', 'Z', 'L', '1'};
constexpr uint8_t kVersion1 = 1;
constexpr uint8_t kVersion2 = 2;
constexpr uint8_t kKdfPbkdf2 = 1;
constexpr size_t kSaltLen = 16;
constexpr size_t kNonceLen = 12;
constexpr size_t kKekLen = 32;
constexpr size_t kTagLen = 16;
constexpr uint32_t kDefaultIters = 100000;
// Shortest passphrase accepted for a new wrap or a change. Unlocking an
// existing wrap accepts any non-empty passphrase.
constexpr size_t kMinPassLen = 6;
constexpr size_t kEdPrivLen = 64;
constexpr size_t kMtPrivLen = 32;
constexpr size_t kMaxPayload = kEdPrivLen + kMtPrivLen;
// Upper bound on a stored blob; v2 is 4+2+4+1+16+1+12+2+96+16 = 154.
constexpr size_t kMaxBlob = 256;
// Iteration counts outside this range are refused when reading a blob,
// so a corrupt count cannot stall the device for hours.
constexpr uint32_t kMaxIters = 10000000;

struct Parsed {
    uint8_t version;
    uint32_t iters;
    const uint8_t* salt;
    size_t saltLen;
    const uint8_t* nonce;
    size_t nonceLen;
    const uint8_t* ct;   // ciphertext followed by the tag
    size_t ctLen;
};

// Parse a blob. Returns nullptr on success or a reason string.
const char* parse(const uint8_t* blob, size_t len, Parsed* out);

// Encode a v2 blob into out (kMaxBlob bytes). Returns its length, 0 on
// overflow.
size_t encode(uint32_t iters, const uint8_t salt[kSaltLen], const uint8_t nonce[kNonceLen],
              const uint8_t* ct, size_t ctLen, uint8_t* out);

}  // namespace idwrap
