#include "history_seal.h"
#include "ez_crypto.h"
#include <cstring>

namespace ezhist {

// AAD = magic || version || name. Returns its length, 0 on a bad name.
static size_t buildAad(const char* name, size_t nameLen, uint8_t* aad) {
    if (!name || nameLen == 0 || nameLen > kMaxNameLen) return 0;
    memcpy(aad, kMagic, 4);
    aad[4] = kVersion;
    memcpy(aad + 5, name, nameLen);
    return 5 + nameLen;
}

bool seal(const uint8_t key[kKeyLen], const char* name, size_t nameLen,
          const uint8_t nonce[kNonceLen], const uint8_t* pt, size_t ptLen,
          uint8_t* out) {
    uint8_t aad[5 + kMaxNameLen];
    size_t aadLen = buildAad(name, nameLen, aad);
    if (!aadLen) return false;
    memcpy(out, kMagic, 4);
    out[4] = kVersion;
    memcpy(out + 5, nonce, kNonceLen);
    return ezcrypto::aesGcmEncrypt(key, kKeyLen, nonce, kNonceLen, aad, aadLen,
                                   pt, ptLen, out + kHeaderLen);
}

OpenResult open(const uint8_t key[kKeyLen], const char* name, size_t nameLen,
                const uint8_t* blob, size_t blobLen, uint8_t* out, size_t* outLen) {
    if (blobLen < kOverhead) return OpenResult::TooShort;
    if (memcmp(blob, kMagic, 4) != 0) return OpenResult::BadMagic;
    if (blob[4] != kVersion) return OpenResult::BadVersion;
    uint8_t aad[5 + kMaxNameLen];
    size_t aadLen = buildAad(name, nameLen, aad);
    if (!aadLen) return OpenResult::BadName;
    // aesGcmDecrypt takes ciphertext || tag and its combined length.
    size_t ctAndTagLen = blobLen - kHeaderLen;
    if (!ezcrypto::aesGcmDecrypt(key, kKeyLen, blob + 5, kNonceLen, aad, aadLen,
                                 blob + kHeaderLen, ctAndTagLen, out)) {
        return OpenResult::AuthFailed;
    }
    *outLen = ctAndTagLen - kTagLen;
    return OpenResult::Ok;
}

const char* resultName(OpenResult r) {
    switch (r) {
        case OpenResult::Ok: return "ok";
        case OpenResult::TooShort: return "too short";
        case OpenResult::BadMagic: return "bad magic";
        case OpenResult::BadVersion: return "unsupported version";
        case OpenResult::BadName: return "bad name";
        case OpenResult::AuthFailed: return "authentication failed";
    }
    return "?";
}

}  // namespace ezhist
