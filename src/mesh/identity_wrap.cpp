// Passphrase wrap ceremony for the identity private key (issue #118).
// Format and hooks: identity_wrap.h. NVS rules (which entries may exist
// together, the boot rollback) stay in identity.cpp.
//
// Two-phase commit: every operation writes id_wrap first and only then
// deletes a plaintext key, so a power cut leaves either the old state or
// both copies. Identity::init() treats "plaintext + id_wrap" as an
// interrupted wrap and deletes id_wrap. Each new blob is read back from
// NVS and decrypted before anything is deleted.
#include "identity_wrap.h"
#include "identity.h"
#include <Arduino.h>
#include <Crypto.h>  // clean(): wipe that the compiler cannot elide
#include <esp_core_dump.h>
#include <esp_random.h>
#include <cstring>
#include "../util/ez_crypto.h"

namespace idwrap {

static uint32_t rd32(const uint8_t* p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) |
           ((uint32_t)p[3] << 24);
}

const char* parse(const uint8_t* blob, size_t len, Parsed* out) {
    if (!blob || len < 4 + 2 + 4 + 1 + 1 + 2) return "too short";
    if (memcmp(blob, kMagic, 4) != 0) return "bad magic";
    size_t off = 4;
    uint8_t version = blob[off++];
    if (version != kVersion1 && version != kVersion2) return "version mismatch";
    if (blob[off++] != kKdfPbkdf2) return "unsupported kdf";
    uint32_t iters = rd32(blob + off);
    off += 4;
    if (iters == 0 || iters > kMaxIters) return "bad iteration count";
    size_t saltLen = blob[off++];
    if (saltLen == 0 || off + saltLen > len) return "truncated salt";
    const uint8_t* salt = blob + off;
    off += saltLen;
    if (off + 1 > len) return "truncated nonce";
    size_t nonceLen = blob[off++];
    if (nonceLen == 0 || nonceLen > 16 || off + nonceLen > len) return "truncated nonce";
    const uint8_t* nonce = blob + off;
    off += nonceLen;
    if (off + 2 > len) return "truncated ct";
    size_t ctLen = (size_t)blob[off] | ((size_t)blob[off + 1] << 8);
    off += 2;
    if (off + ctLen > len) return "truncated ct";
    if (ctLen < kTagLen || ctLen - kTagLen > kMaxPayload) return "bad ct length";
    *out = {version, iters, salt, saltLen, nonce, nonceLen, blob + off, ctLen};
    return nullptr;
}

size_t encode(uint32_t iters, const uint8_t salt[kSaltLen], const uint8_t nonce[kNonceLen],
              const uint8_t* ct, size_t ctLen, uint8_t* out) {
    size_t n = 4 + 2 + 4 + 1 + kSaltLen + 1 + kNonceLen + 2 + ctLen;
    if (n > kMaxBlob || ctLen > 0xFFFF) return 0;
    size_t off = 0;
    memcpy(out, kMagic, 4);
    off += 4;
    out[off++] = kVersion2;
    out[off++] = kKdfPbkdf2;
    for (int i = 0; i < 4; i++) out[off++] = (uint8_t)(iters >> (8 * i));
    out[off++] = (uint8_t)kSaltLen;
    memcpy(out + off, salt, kSaltLen);
    off += kSaltLen;
    out[off++] = (uint8_t)kNonceLen;
    memcpy(out + off, nonce, kNonceLen);
    off += kNonceLen;
    out[off++] = (uint8_t)(ctLen & 0xFF);
    out[off++] = (uint8_t)(ctLen >> 8);
    memcpy(out + off, ct, ctLen);
    return n;
}

}  // namespace idwrap

namespace {

using namespace idwrap;

// Payload buffer plus everything derived from the passphrase; wiped on
// scope exit so no early return leaves key material on the stack.
struct Secrets {
    uint8_t payload[kMaxPayload];
    size_t len = 0;
    uint8_t kek[kKekLen];
    ~Secrets() {
        clean(payload, sizeof(payload));
        clean(kek, sizeof(kek));
    }
};

struct Blob {
    uint8_t bytes[kMaxBlob];
    size_t len = 0;
};

// Decrypt `blob` under the passphrase. Fills s.payload / s.len / s.kek
// and *version. A wrong passphrase and a payload of an unexpected size
// both report "auth failed".
const char* openBlob(const Blob& blob, const uint8_t* pw, size_t pwLen, const uint8_t* pub,
                     Secrets& s, uint8_t* version) {
    Parsed p;
    if (const char* why = parse(blob.bytes, blob.len, &p)) return why;
    if (!ezcrypto::pbkdf2Sha256(pw, pwLen, p.salt, p.saltLen, p.iters, s.kek, kKekLen)) {
        return "kdf failure";
    }
    size_t ptLen = p.ctLen - kTagLen;
    if (!ezcrypto::aesGcmDecrypt(s.kek, kKekLen, p.nonce, p.nonceLen, pub,
                                 ED25519_PUBLIC_KEY_SIZE, p.ct, p.ctLen, s.payload)) {
        return "auth failed";
    }
    bool sizeOk = ptLen == kEdPrivLen || (p.version == kVersion2 && ptLen == kMaxPayload);
    if (!sizeOk) {
        clean(s.payload, sizeof(s.payload));
        return "auth failed";
    }
    s.len = ptLen;
    *version = p.version;
    return nullptr;
}

// Seal s.payload under a fresh salt and nonce. Leaves the new KEK in s.kek
// for verifyStored().
const char* seal(const uint8_t* pw, size_t pwLen, const uint8_t* pub, uint32_t iters,
                 Secrets& s, Blob& out) {
    uint8_t salt[kSaltLen], nonce[kNonceLen];
    esp_fill_random(salt, sizeof(salt));
    esp_fill_random(nonce, sizeof(nonce));
    if (!ezcrypto::pbkdf2Sha256(pw, pwLen, salt, sizeof(salt), iters, s.kek, kKekLen)) {
        return "kdf failure";
    }
    uint8_t ct[kMaxPayload + kTagLen];
    bool ok = ezcrypto::aesGcmEncrypt(s.kek, kKekLen, nonce, sizeof(nonce), pub,
                                      ED25519_PUBLIC_KEY_SIZE, s.payload, s.len, ct);
    if (ok) out.len = encode(iters, salt, nonce, ct, s.len + kTagLen, out.bytes);
    clean(ct, sizeof(ct));
    if (!ok) return "encrypt failure";
    if (!out.len) return "encode failure";
    return nullptr;
}

// Read id_wrap back from NVS and decrypt it with the KEK seal() left in
// s.kek (the stored salt has to be intact for that to work). True when it
// is a v2 blob holding exactly s.payload. Catches a framing bug or a bad
// NVS write before the plaintext is deleted, not at the next boot.
const char* verifyStored(const uint8_t* pub, const Secrets& s) {
    Blob stored;
    if (!Identity::readWrappedBlob(stored.bytes, &stored.len, sizeof(stored.bytes))) {
        return "readback failed";
    }
    Parsed p;
    if (parse(stored.bytes, stored.len, &p) || p.version != kVersion2) return "decode failed";
    uint8_t pt[kMaxPayload];
    bool ok = p.ctLen - kTagLen == s.len &&
              ezcrypto::aesGcmDecrypt(s.kek, kKekLen, p.nonce, p.nonceLen, pub,
                                      ED25519_PUBLIC_KEY_SIZE, p.ct, p.ctLen, pt) &&
              memcmp(pt, s.payload, s.len) == 0;
    clean(pt, sizeof(pt));
    return ok ? nullptr : "decrypt mismatch";
}

bool readStored(Blob& b) {
    return Identity::readWrappedBlob(b.bytes, &b.len, sizeof(b.bytes));
}

bool fail(const char** err, const char* why) {
    if (err) *err = why;
    return false;
}

bool succeed(const char** err) {
    if (err) *err = nullptr;
    return true;
}

// Self-test failure text with the reason appended, kept in a static
// buffer so callers can hold a plain const char*.
const char* selfTestReason(const char* prefix, const char* why) {
    static char buf[64];
    snprintf(buf, sizeof(buf), "%s: %s", prefix, why);
    return buf;
}

}  // namespace

bool Identity::wrapWithPassphrase(const uint8_t* pw, size_t pwLen, const IdWrapKeyHooks* mt,
                                  const char** err, uint32_t iterations) {
    if (!pw || pwLen == 0) return fail(err, "passphrase required");
    if (pwLen < kMinPassLen) return fail(err, "passphrase too short");
    if (hasWrappedBlob()) return fail(err, "already wrapped");
    if (_locked) return fail(err, "device is locked");
    if (!_hasKeypair) return fail(err, "no keypair");

    Secrets s;
    memcpy(s.payload, _privateKey, kEdPrivLen);
    s.len = kEdPrivLen;
    bool haveMt = mt && mt->keyForWrap && mt->keyForWrap(s.payload + kEdPrivLen);
    if (haveMt) s.len = kMaxPayload;

    Blob blob;
    if (const char* why = seal(pw, pwLen, _publicKey, iterations ? iterations : kDefaultIters,
                               s, blob)) {
        return fail(err, why);
    }
    if (!writeWrappedBlob(blob.bytes, blob.len)) return fail(err, "nvs write failed");
    if (const char* why = verifyStored(_publicKey, s)) {
        // The plaintext key is still stored, so deleting the blob is allowed.
        deleteWrappedBlob();
        return fail(err, selfTestReason("self-test failed", why));
    }
    if (!deletePlainPrivateKey()) {
        // Both copies stored: the next boot rolls the wrap back.
        return fail(err, "delete plaintext failed; reboot to roll back");
    }
    // Deleting the Ed25519 plaintext committed the wrap, so the Meshtastic
    // plaintext goes second: a power cut in between leaves a copy that
    // unlock deletes.
    if (haveMt && !(mt->deletePlain && mt->deletePlain())) {
        return fail(err, "wrapped, but the plaintext Meshtastic key remains; unlock to retry");
    }
    // A crash snapshot taken before the wrap can hold the plaintext key
    // from RAM; drop it so the key is not left in flash.
    esp_core_dump_image_erase();
    return succeed(err);
}

bool Identity::unlockWithPassphrase(const uint8_t* pw, size_t pwLen, const char* nodeName,
                                    const IdWrapKeyHooks* mt, const char** err) {
    if (!pw || pwLen == 0) return fail(err, "passphrase required");
    if (!hasWrappedBlob()) return fail(err, "not wrapped");
    if (!_locked) return fail(err, "not locked");

    Blob blob;
    if (!readStored(blob)) return fail(err, "no wrapped blob");
    Secrets s;
    uint8_t version = 0;
    if (const char* why = openBlob(blob, pw, pwLen, _publicKey, s, &version)) {
        return fail(err, why);
    }
    uint8_t pub[ED25519_PUBLIC_KEY_SIZE];
    memcpy(pub, _publicKey, sizeof(pub));
    if (!unlock(s.payload, pub, nodeName)) return fail(err, "identity unlock failed");

    // The identity is usable from here on; a Meshtastic key problem only
    // costs PKI direct messages, so it is logged, not returned. Failures
    // leave the old blob and any plaintext key in place for the next
    // unlock to retry.
    if (!mt) return succeed(err);
    const char* mtErr = nullptr;
    if (s.len == kMaxPayload) {
        if (!(mt->loadFromWrap && mt->loadFromWrap(s.payload + kEdPrivLen))) {
            mtErr = "meshtastic key load failed";
        } else if (mt->hasPlain && mt->hasPlain() && !(mt->deletePlain && mt->deletePlain())) {
            mtErr = "plaintext meshtastic key delete failed";
        }
    } else if (!(mt->keyForWrap && mt->keyForWrap(s.payload + kEdPrivLen))) {
        mtErr = "no meshtastic key";
    } else {
        // Blob without a Meshtastic key (v1, or wrapped before one
        // existed): re-seal it with the key under the same passphrase.
        s.len = kMaxPayload;
        Blob fresh;
        if ((mtErr = seal(pw, pwLen, _publicKey, kDefaultIters, s, fresh)) == nullptr) {
            if (!writeWrappedBlob(fresh.bytes, fresh.len)) {
                mtErr = "nvs write failed";
            } else if (const char* why = verifyStored(_publicKey, s)) {
                writeWrappedBlob(blob.bytes, blob.len);
                mtErr = selfTestReason("migration self-test failed", why);
            } else if (!(mt->deletePlain && mt->deletePlain())) {
                mtErr = "plaintext meshtastic key delete failed";
            }
        }
    }
    if (mtErr) Serial.printf("[Identity] %s\n", mtErr);
    return succeed(err);
}

bool Identity::unwrapWithPassphrase(const uint8_t* pw, size_t pwLen, const IdWrapKeyHooks* mt,
                                    const char** err) {
    if (!pw || pwLen == 0) return fail(err, "passphrase required");
    if (!hasWrappedBlob()) return fail(err, "not wrapped");
    if (_locked) return fail(err, "unlock first");

    Blob blob;
    if (!readStored(blob)) return fail(err, "no wrapped blob");
    Secrets s;
    uint8_t version = 0;
    if (const char* why = openBlob(blob, pw, pwLen, _publicKey, s, &version)) {
        return fail(err, why);
    }
    // Meshtastic key first: once the Ed25519 plaintext exists, boot
    // treats plaintext + id_wrap as a half-done wrap and deletes id_wrap,
    // which would lose a Meshtastic key stored only there.
    if (s.len == kMaxPayload && mt &&
        !(mt->writePlain && mt->writePlain(s.payload + kEdPrivLen))) {
        return fail(err, "write plain meshtastic key failed");
    }
    if (!writePlainPrivateKey(s.payload)) return fail(err, "write plain key failed");
    if (!deleteWrappedBlob()) return fail(err, "delete wrapped blob failed");
    return succeed(err);
}

bool Identity::changePassphrase(const uint8_t* oldPw, size_t oldLen, const uint8_t* newPw,
                                size_t newLen, const IdWrapKeyHooks* mt, const char** err,
                                uint32_t iterations) {
    if (!newPw || newLen == 0) return fail(err, "new passphrase required");
    if (newLen < kMinPassLen) return fail(err, "passphrase too short");
    if (!oldPw || oldLen == 0) return fail(err, "passphrase required");
    if (!hasWrappedBlob()) return fail(err, "not wrapped");

    Blob old;
    if (!readStored(old)) return fail(err, "old blob missing");
    Secrets s;
    uint8_t version = 0;
    if (const char* why = openBlob(old, oldPw, oldLen, _publicKey, s, &version)) {
        return fail(err, why);
    }
    // A blob without a Meshtastic key picks one up here, as on unlock.
    bool freshMt = s.len == kEdPrivLen && mt && mt->keyForWrap &&
                   mt->keyForWrap(s.payload + kEdPrivLen);
    if (freshMt) s.len = kMaxPayload;

    Blob blob;
    if (const char* why = seal(newPw, newLen, _publicKey,
                               iterations ? iterations : kDefaultIters, s, blob)) {
        return fail(err, why);
    }
    if (!writeWrappedBlob(blob.bytes, blob.len)) return fail(err, "nvs write failed");
    if (const char* why = verifyStored(_publicKey, s)) {
        // Put the old blob back so the old passphrase still works.
        if (!writeWrappedBlob(old.bytes, old.len)) {
            static char buf[80];
            snprintf(buf, sizeof(buf), "self-test failed: %s; rollback also failed", why);
            return fail(err, buf);
        }
        return fail(err, selfTestReason("self-test failed", why));
    }
    if (freshMt && mt->deletePlain) mt->deletePlain();
    return succeed(err);
}
