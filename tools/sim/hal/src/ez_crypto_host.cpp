// Simulator implementation of util/ez_crypto.h on the rweather Crypto
// library (the firmware already links it for Ed25519 / Curve25519), so the
// native and WebAssembly builds need no OpenSSL or mbedTLS. Same contract
// as the PSA-backed firmware version: ECB lengths must be a multiple of
// 16, CTR increments the low 32 bits of the counter big-endian, GCM
// appends / checks a 16-byte tag, CCM uses an 8-byte tag and no AAD.
#include "util/ez_crypto.h"
#include "util/pbkdf2_sha256.h"
#include <AES.h>
#include <GCM.h>
#include <SHA256.h>
#include <SHA512.h>
#include <Crypto.h>
#include <cstring>
#include <map>
#include <memory>
#include <new>

namespace ezcrypto {

bool init() { return true; }

bool sha256(const uint8_t* data, size_t len, uint8_t out[32]) {
    SHA256 h;
    h.update(data, len);
    h.finalize(out, 32);
    return true;
}

bool sha512(const uint8_t* data, size_t len, uint8_t out[64]) {
    SHA512 h;
    h.update(data, len);
    h.finalize(out, 64);
    return true;
}

bool hmacSha256(const uint8_t* key, size_t keyLen, const uint8_t* data, size_t len, uint8_t out[32]) {
    SHA256 h;
    h.resetHMAC(key, keyLen);
    h.update(data, len);
    h.finalizeHMAC(key, keyLen, out, 32);
    return true;
}

// A block cipher for a 16/24/32-byte AES key, or null for another length.
static std::unique_ptr<BlockCipher> aes(const uint8_t* key, size_t keyLen) {
    std::unique_ptr<BlockCipher> c;
    if (keyLen == 16) c.reset(new AES128);
    else if (keyLen == 24) c.reset(new AES192);
    else if (keyLen == 32) c.reset(new AES256);
    else return nullptr;
    c->setKey(key, keyLen);
    return c;
}

static bool ecb(bool encrypt, const uint8_t* key, size_t keyLen, const uint8_t* in, uint8_t* out, size_t len) {
    if (len % 16) return false;
    auto c = aes(key, keyLen);
    if (!c) return false;
    for (size_t off = 0; off < len; off += 16) {
        if (encrypt) c->encryptBlock(out + off, in + off);
        else c->decryptBlock(out + off, in + off);
    }
    return true;
}

bool aes128EcbEncrypt(const uint8_t key[16], const uint8_t* in, uint8_t* out, size_t len) {
    return ecb(true, key, 16, in, out, len);
}

bool aes128EcbDecrypt(const uint8_t key[16], const uint8_t* in, uint8_t* out, size_t len) {
    return ecb(false, key, 16, in, out, len);
}

bool aesCtr(const uint8_t* key, size_t keyLen, const uint8_t iv[16], const uint8_t* in, uint8_t* out, size_t len) {
    if (keyLen != 16 && keyLen != 32) return false;
    auto c = aes(key, keyLen);
    uint8_t counter[16], stream[16];
    memcpy(counter, iv, 16);
    for (size_t off = 0; off < len; off += 16) {
        c->encryptBlock(stream, counter);
        size_t n = len - off < 16 ? len - off : 16;
        for (size_t i = 0; i < n; i++) out[off + i] = in[off + i] ^ stream[i];
        for (int i = 15; i >= 12; i--) {
            if (++counter[i] != 0) break;
        }
    }
    clean(stream, sizeof(stream));
    clean(counter, sizeof(counter));
    return true;
}

bool pbkdf2Sha256(const uint8_t* pw, size_t pwLen, const uint8_t* salt, size_t saltLen, uint32_t iterations,
                  uint8_t* out, size_t outLen) {
    return pbkdf2Sha256Soft(pw, pwLen, salt, saltLen, iterations, out, outLen);
}

template <typename Cipher>
static bool gcmRun(bool encrypt, const uint8_t* key, size_t keyLen, const uint8_t* nonce, size_t nonceLen,
                   const uint8_t* aad, size_t aadLen, const uint8_t* in, size_t len, uint8_t* out,
                   const uint8_t* tagIn, uint8_t* tagOut) {
    GCM<Cipher> g;
    if (!g.setKey(key, keyLen) || !g.setIV(nonce, nonceLen)) return false;
    if (aadLen) g.addAuthData(aad, aadLen);
    if (encrypt) {
        g.encrypt(out, in, len);
        g.computeTag(tagOut, 16);
        return true;
    }
    g.decrypt(out, in, len);
    if (!g.checkTag(tagIn, 16)) {
        clean(out, len);
        return false;
    }
    return true;
}

static bool gcm(bool encrypt, const uint8_t* key, size_t keyLen, const uint8_t* nonce, size_t nonceLen,
                const uint8_t* aad, size_t aadLen, const uint8_t* in, size_t len, uint8_t* out,
                const uint8_t* tagIn, uint8_t* tagOut) {
    if (nonceLen == 0) return false;
    switch (keyLen) {
        case 16: return gcmRun<AES128>(encrypt, key, keyLen, nonce, nonceLen, aad, aadLen, in, len, out, tagIn, tagOut);
        case 24: return gcmRun<AES192>(encrypt, key, keyLen, nonce, nonceLen, aad, aadLen, in, len, out, tagIn, tagOut);
        case 32: return gcmRun<AES256>(encrypt, key, keyLen, nonce, nonceLen, aad, aadLen, in, len, out, tagIn, tagOut);
        default: return false;
    }
}

bool aesGcmEncrypt(const uint8_t* key, size_t keyLen, const uint8_t* nonce, size_t nonceLen, const uint8_t* aad,
                   size_t aadLen, const uint8_t* pt, size_t ptLen, uint8_t* out) {
    return gcm(true, key, keyLen, nonce, nonceLen, aad, aadLen, pt, ptLen, out, nullptr, out + ptLen);
}

bool aesGcmDecrypt(const uint8_t* key, size_t keyLen, const uint8_t* nonce, size_t nonceLen, const uint8_t* aad,
                   size_t aadLen, const uint8_t* ctAndTag, size_t ctLen, uint8_t* out) {
    if (ctLen < 16) return false;
    return gcm(false, key, keyLen, nonce, nonceLen, aad, aadLen, ctAndTag, ctLen - 16, out,
               ctAndTag + ctLen - 16, nullptr);
}

// AES-CCM (RFC 3610 / NIST SP 800-38C) with an 8-byte tag and no
// associated data, as PSA_ALG_AEAD_WITH_SHORTENED_TAG(PSA_ALG_CCM, 8).
bool aesCcm8(bool encrypt, const uint8_t* key, size_t keyLen, const uint8_t* nonce, size_t nonceLen,
             const uint8_t* in, size_t len, uint8_t* out, uint8_t tag[8]) {
    if (len > 256 || nonceLen < 7 || nonceLen > 13) return false;
    auto c = aes(key, keyLen);
    if (!c) return false;
    const size_t L = 15 - nonceLen;  // bytes of the length / counter field
    auto counterBlock = [&](uint8_t blk[16], uint32_t i) {
        memset(blk, 0, 16);
        blk[0] = (uint8_t)(L - 1);
        memcpy(blk + 1, nonce, nonceLen);
        for (size_t k = 0; k < L && k < 4; k++) blk[15 - k] = (uint8_t)(i >> (8 * k));
    };
    uint8_t s[16], a[16];
    // CTR: block 0 encrypts the tag, blocks 1.. the payload.
    uint8_t* plain = encrypt ? const_cast<uint8_t*>(in) : out;
    if (!encrypt) {
        for (size_t off = 0; off < len; off += 16) {
            counterBlock(a, (uint32_t)(off / 16 + 1));
            c->encryptBlock(s, a);
            for (size_t i = 0; i < 16 && off + i < len; i++) out[off + i] = in[off + i] ^ s[i];
        }
    }
    // CBC-MAC over B0 and the payload.
    uint8_t x[16];
    memset(x, 0, 16);
    x[0] = (uint8_t)(((8 - 2) / 2) << 3 | (L - 1));
    memcpy(x + 1, nonce, nonceLen);
    for (size_t k = 0; k < L; k++) x[15 - k] = k < sizeof(size_t) ? (uint8_t)(len >> (8 * k)) : 0;
    c->encryptBlock(x, x);
    for (size_t off = 0; off < len; off += 16) {
        for (size_t i = 0; i < 16 && off + i < len; i++) x[i] ^= plain[off + i];
        c->encryptBlock(x, x);
    }
    counterBlock(a, 0);
    c->encryptBlock(s, a);
    uint8_t t[8];
    for (int i = 0; i < 8; i++) t[i] = x[i] ^ s[i];
    bool ok = true;
    if (encrypt) {
        for (size_t off = 0; off < len; off += 16) {
            counterBlock(a, (uint32_t)(off / 16 + 1));
            c->encryptBlock(s, a);
            for (size_t i = 0; i < 16 && off + i < len; i++) out[off + i] = in[off + i] ^ s[i];
        }
        memcpy(tag, t, 8);
    } else if (!secure_compare(t, tag, 8)) {
        clean(out, len);
        ok = false;
    }
    clean(s, sizeof(s));
    clean(x, sizeof(x));
    return ok;
}

// ---- Sha256: SHA256 object placed in the PSA operation's storage --------

static_assert(sizeof(SHA256) <= sizeof(psa_hash_operation_t::state), "SHA256 state does not fit");

static SHA256* sha(psa_hash_operation_t& op) { return reinterpret_cast<SHA256*>(op.state); }

Sha256::Sha256() { _op.active = false; }
Sha256::~Sha256() { abort(); }

void Sha256::begin() {
    abort();
    new (_op.state) SHA256();
    _op.active = true;
}

void Sha256::update(const uint8_t* data, size_t len) {
    if (_op.active) sha(_op)->update(data, len);
}

bool Sha256::finish(uint8_t out[32]) {
    if (!_op.active) return false;
    sha(_op)->finalize(out, 32);
    abort();
    return true;
}

void Sha256::abort() {
    if (_op.active) sha(_op)->~SHA256();
    _op.active = false;
}

bool Sha256::copyFrom(const Sha256& other) {
    abort();
    if (!other._op.active) return false;
    new (_op.state) SHA256(*reinterpret_cast<const SHA256*>(other._op.state));
    _op.active = true;
    return true;
}

// ---- Aes128Key: keys kept in a table indexed by id ----------------------

static std::map<psa_key_id_t, std::unique_ptr<AES128>>& keys() {
    static std::map<psa_key_id_t, std::unique_ptr<AES128>> k;
    return k;
}

Aes128Key::Aes128Key(const uint8_t key[16]) {
    static psa_key_id_t next = 1;
    auto c = std::make_unique<AES128>();
    c->setKey(key, 16);
    _id = next++;
    keys()[_id] = std::move(c);
}

Aes128Key::~Aes128Key() { keys().erase(_id); }

bool Aes128Key::encrypt(const uint8_t* in, uint8_t* out, size_t len) const {
    auto it = keys().find(_id);
    if (it == keys().end() || len % 16) return false;
    for (size_t off = 0; off < len; off += 16) it->second->encryptBlock(out + off, in + off);
    return true;
}

bool Aes128Key::decrypt(const uint8_t* in, uint8_t* out, size_t len) const {
    auto it = keys().find(_id);
    if (it == keys().end() || len % 16) return false;
    for (size_t off = 0; off < len; off += 16) it->second->decryptBlock(out + off, in + off);
    return true;
}

}  // namespace ezcrypto
