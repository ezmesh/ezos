// Sealed message-history files (format "EZH1").
//
// Every history file is one AES-256-GCM sealed blob:
//
//   [magic:4 "EZH1"][version:1 = 1][nonce:12][ciphertext:N][tag:16]
//
// AAD = magic || version || name, where `name` is the logical store
// name ("dm", "ch/<channel>"). Binding the name stops a file for one
// conversation being swapped in for another. The nonce is fresh from
// the hardware RNG on every write, so rewriting the same file never
// reuses a (key, nonce) pair in practice (96-bit random nonces).
//
// The key is HKDF-SHA256(ikm = identity private key, salt = empty,
// info = kHistoryKeyInfo), derived inside Identity and never handed to
// Lua. Pure code: no hardware headers, so the host tests can build it.
#pragma once

#include <cstddef>
#include <cstdint>

namespace ezhist {

constexpr uint8_t kMagic[4] = {'E', 'Z', 'H', '1'};
constexpr uint8_t kVersion = 1;
constexpr size_t kNonceLen = 12;
constexpr size_t kTagLen = 16;
constexpr size_t kHeaderLen = 4 + 1 + kNonceLen;
constexpr size_t kOverhead = kHeaderLen + kTagLen;
constexpr size_t kKeyLen = 32;
constexpr size_t kMaxNameLen = 64;
// HKDF info label for the history key. Changing it orphans every
// existing history file.
constexpr const char* kHistoryKeyInfo = "ezos-history-v1";

enum class OpenResult { Ok, TooShort, BadMagic, BadVersion, BadName, AuthFailed };

// out must hold ptLen + kOverhead bytes.
bool seal(const uint8_t key[kKeyLen], const char* name, size_t nameLen,
          const uint8_t nonce[kNonceLen], const uint8_t* pt, size_t ptLen,
          uint8_t* out);

// out must hold blobLen - kOverhead bytes (when blobLen >= kOverhead).
// On Ok, *outLen is the plaintext length.
OpenResult open(const uint8_t key[kKeyLen], const char* name, size_t nameLen,
                const uint8_t* blob, size_t blobLen, uint8_t* out, size_t* outLen);

const char* resultName(OpenResult r);

}  // namespace ezhist
