#include "admin_proto.h"

#include <cstring>

namespace ezadmin {
namespace {

void putU64(uint8_t* p, uint64_t v) {
    for (int i = 0; i < 8; i++) p[i] = (uint8_t)(v >> (8 * i));
}

uint64_t getU64(const uint8_t* p) {
    uint64_t v = 0;
    for (int i = 0; i < 8; i++) v |= (uint64_t)p[i] << (8 * i);
    return v;
}

void putHdr(uint8_t* p, uint8_t type) {
    p[0] = kMagic0;
    p[1] = kMagic1;
    p[2] = kVersion;
    p[3] = type;
}

// Seals plaintext after an already written AAD of aadLen bytes.
size_t sealAfter(const Crypto& c, const uint8_t key[16], const uint8_t nonce[kNonceLen],
                 size_t aadLen, const uint8_t* plain, size_t plainLen, uint8_t* out,
                 size_t cap) {
    if (plainLen > kMaxPlain) return 0;
    size_t total = aadLen + kNonceLen + plainLen + kTagLen;
    if (total > cap) return 0;
    memcpy(out + aadLen, nonce, kNonceLen);
    if (!c.gcmEncrypt(key, nonce, out, aadLen, plain, plainLen, out + aadLen + kNonceLen)) {
        return 0;
    }
    return total;
}

bool openAfter(const Crypto& c, const uint8_t key[16], const uint8_t* buf, size_t len,
               size_t aadLen, uint8_t* plain, size_t& plainLen) {
    if (len < aadLen + kNonceLen + kTagLen) return false;
    size_t ctLen = len - aadLen - kNonceLen;
    if (ctLen - kTagLen > kMaxPlain) return false;
    if (!c.gcmDecrypt(key, buf + aadLen, buf, aadLen, buf + aadLen + kNonceLen, ctLen, plain)) {
        return false;
    }
    plainLen = ctLen - kTagLen;
    return true;
}

}  // namespace

bool deriveKey(const Crypto& c, const uint8_t shared[32], uint8_t key[16]) {
    static const char kLabel[] = "ezhome-admin-v1";
    uint8_t buf[sizeof(kLabel) - 1 + 32];
    memcpy(buf, kLabel, sizeof(kLabel) - 1);
    memcpy(buf + sizeof(kLabel) - 1, shared, 32);
    uint8_t h[32];
    bool ok = c.sha256(buf, sizeof(buf), h);
    if (ok) memcpy(key, h, 16);
    memset(buf, 0, sizeof(buf));
    memset(h, 0, sizeof(h));
    return ok;
}

bool pairCommit(const Crypto& c, const uint8_t clientNonce[kPairNonceLen], uint8_t out[32]) {
    static const char kLabel[] = "ezhome-pair-c1";
    constexpr size_t L = sizeof(kLabel) - 1;
    uint8_t buf[L + kPairNonceLen];
    memcpy(buf, kLabel, L);
    memcpy(buf + L, clientNonce, kPairNonceLen);
    return c.sha256(buf, sizeof(buf), out);
}

uint32_t confirmCode(const Crypto& c, const uint8_t nodePub[32], const uint8_t adminPub[32],
                     const uint8_t nodeNonce[kPairNonceLen],
                     const uint8_t clientNonce[kPairNonceLen]) {
    static const char kLabel[] = "ezhome-pair-v2";
    constexpr size_t L = sizeof(kLabel) - 1;
    uint8_t buf[L + 64 + 2 * kPairNonceLen];
    uint8_t* p = buf;
    memcpy(p, kLabel, L); p += L;
    memcpy(p, nodePub, 32); p += 32;
    memcpy(p, adminPub, 32); p += 32;
    memcpy(p, nodeNonce, kPairNonceLen); p += kPairNonceLen;
    memcpy(p, clientNonce, kPairNonceLen);
    uint8_t h[32] = {};
    c.sha256(buf, sizeof(buf), h);
    uint32_t v = ((uint32_t)h[0] << 24) | ((uint32_t)h[1] << 16) | ((uint32_t)h[2] << 8) | h[3];
    return v % 1000000u;
}

uint8_t frameType(const uint8_t* buf, size_t len) {
    if (len < kHdrLen || buf[0] != kMagic0 || buf[1] != kMagic1 || buf[2] != kVersion) return 0;
    uint8_t t = buf[3];
    return (t >= kTypeInfoReq && t <= kTypePairReq) ? t : 0;
}

bool parseRequestHeader(const uint8_t* buf, size_t len, Request& out) {
    uint8_t t = frameType(buf, len);
    if (t == kTypeReq) {
        if (len < kReqOverhead) return false;
        out.type = t;
        memcpy(out.to, buf + 4, kNodeIdLen);
        memcpy(out.from, buf + 8, kAdminIdLen);
        out.fromPub = nullptr;
        out.counter = getU64(buf + 16);
        return true;
    }
    if (t == kTypePairReq) {
        if (len < kPairOverhead) return false;
        out.type = t;
        memcpy(out.to, buf + 4, kNodeIdLen);
        out.fromPub = buf + 8;
        memcpy(out.from, buf + 8, kAdminIdLen);
        out.counter = getU64(buf + 40);
        return true;
    }
    return false;
}

bool openRequest(const Crypto& c, const uint8_t key[16], const uint8_t* buf, size_t len,
                 uint8_t* plain, size_t& plainLen) {
    uint8_t t = frameType(buf, len);
    size_t aad = t == kTypeReq ? kReqAadLen : t == kTypePairReq ? kPairAadLen : 0;
    if (aad == 0) return false;
    return openAfter(c, key, buf, len, aad, plain, plainLen);
}

size_t sealRequest(const Crypto& c, const uint8_t key[16], const uint8_t to[kNodeIdLen],
                   const uint8_t from[kAdminIdLen], const uint8_t* fromPub, uint64_t counter,
                   const uint8_t nonce[kNonceLen], const uint8_t* plain, size_t plainLen,
                   uint8_t* out, size_t cap) {
    if (cap < kPairAadLen) return 0;
    if (fromPub) {
        putHdr(out, kTypePairReq);
        memcpy(out + 4, to, kNodeIdLen);
        memcpy(out + 8, fromPub, 32);
        putU64(out + 40, counter);
        return sealAfter(c, key, nonce, kPairAadLen, plain, plainLen, out, cap);
    }
    putHdr(out, kTypeReq);
    memcpy(out + 4, to, kNodeIdLen);
    memcpy(out + 8, from, kAdminIdLen);
    putU64(out + 16, counter);
    return sealAfter(c, key, nonce, kReqAadLen, plain, plainLen, out, cap);
}

bool parseResponseHeader(const uint8_t* buf, size_t len, Response& out) {
    if (frameType(buf, len) != kTypeResp || len < kRespOverhead) return false;
    memcpy(out.to, buf + 4, kAdminIdLen);
    memcpy(out.from, buf + 12, kNodeIdLen);
    out.counter = getU64(buf + 16);
    return true;
}

bool openResponse(const Crypto& c, const uint8_t key[16], const uint8_t* buf, size_t len,
                  uint8_t* plain, size_t& plainLen) {
    if (frameType(buf, len) != kTypeResp) return false;
    return openAfter(c, key, buf, len, kRespAadLen, plain, plainLen);
}

size_t sealResponse(const Crypto& c, const uint8_t key[16], const uint8_t to[kAdminIdLen],
                    const uint8_t from[kNodeIdLen], uint64_t counter,
                    const uint8_t nonce[kNonceLen], const uint8_t* plain, size_t plainLen,
                    uint8_t* out, size_t cap) {
    if (cap < kRespAadLen) return 0;
    putHdr(out, kTypeResp);
    memcpy(out + 4, to, kAdminIdLen);
    memcpy(out + 12, from, kNodeIdLen);
    putU64(out + 16, counter);
    return sealAfter(c, key, nonce, kRespAadLen, plain, plainLen, out, cap);
}

const AdminEntry* AdminList::owner() const {
    for (size_t i = 0; i < _count; i++) {
        if (_e[i].role == kRoleOwner) return &_e[i];
    }
    return nullptr;
}

size_t AdminList::ownerCount() const {
    size_t n = 0;
    for (size_t i = 0; i < _count; i++) n += _e[i].role == kRoleOwner;
    return n;
}

AdminEntry* AdminList::findById(const uint8_t id[kAdminIdLen]) {
    for (size_t i = 0; i < _count; i++) {
        if (memcmp(_e[i].pub, id, kAdminIdLen) == 0) return &_e[i];
    }
    return nullptr;
}

AdminEntry* AdminList::findByPub(const uint8_t pub[32]) {
    for (size_t i = 0; i < _count; i++) {
        if (memcmp(_e[i].pub, pub, 32) == 0) return &_e[i];
    }
    return nullptr;
}

bool AdminList::add(const uint8_t pub[32], uint8_t role) {
    if (findByPub(pub)) return true;
    // Two keys sharing an 8-byte id would be ambiguous on the wire.
    if (findById(pub) || _count >= kMaxAdmins) return false;
    AdminEntry& e = _e[_count++];
    memcpy(e.pub, pub, 32);
    e.role = role;
    e.counter = 0;
    return true;
}

bool AdminList::removeById(const uint8_t id[kAdminIdLen]) {
    for (size_t i = 0; i < _count; i++) {
        if (memcmp(_e[i].pub, id, kAdminIdLen) != 0) continue;
        if (_e[i].role == kRoleOwner && ownerCount() <= 1) return false;
        for (size_t j = i + 1; j < _count; j++) _e[j - 1] = _e[j];
        _count--;
        return true;
    }
    return false;
}

bool AdminList::setRole(const uint8_t id[kAdminIdLen], uint8_t role) {
    if (role != kRoleOwner && role != kRoleAdmin) return false;
    AdminEntry* e = findById(id);
    if (!e) return false;
    if (e->role == kRoleOwner && role != kRoleOwner && ownerCount() <= 1) return false;
    e->role = role;
    return true;
}

bool AdminList::makePrimary(const uint8_t id[kAdminIdLen]) {
    for (size_t i = 0; i < _count; i++) {
        if (memcmp(_e[i].pub, id, kAdminIdLen) != 0) continue;
        if (_e[i].role != kRoleOwner) return false;
        AdminEntry moved = _e[i];
        for (size_t j = i; j > 0; j--) _e[j] = _e[j - 1];
        _e[0] = moved;
        return true;
    }
    return false;
}

bool AdminList::acceptCounter(AdminEntry& e, uint64_t counter) {
    if (counter <= e.counter) return false;
    e.counter = counter;
    return true;
}

size_t AdminList::serialize(uint8_t out[kAdminBlobLen]) const {
    out[0] = (uint8_t)_count;
    size_t o = 1;
    for (size_t i = 0; i < _count; i++) {
        memcpy(out + o, _e[i].pub, 32);
        out[o + 32] = _e[i].role;
        putU64(out + o + 33, _e[i].counter);
        o += kAdminRecLen;
    }
    return o;
}

bool AdminList::deserialize(const uint8_t* buf, size_t len) {
    _count = 0;
    if (len < 1 || buf[0] > kMaxAdmins || len < 1 + buf[0] * kAdminRecLen) return false;
    for (size_t i = 0; i < buf[0]; i++) {
        const uint8_t* r = buf + 1 + i * kAdminRecLen;
        if (r[32] != kRoleOwner && r[32] != kRoleAdmin) {
            _count = 0;
            return false;
        }
        memcpy(_e[i].pub, r, 32);
        _e[i].role = r[32];
        _e[i].counter = getU64(r + 33);
    }
    _count = buf[0];
    return true;
}

void ReplyCache::put(const uint8_t id[kAdminIdLen], uint64_t counter, const uint8_t* frame,
                     size_t len, uint32_t now) {
    if (len == 0 || len > kMaxFrame) return;
    // A repeat of a cached request replaces its slot rather than taking another.
    Slot* s = &_s[_next];
    for (auto& e : _s) {
        if (e.used && e.counter == counter && memcmp(e.id, id, kAdminIdLen) == 0) s = &e;
    }
    if (s == &_s[_next]) _next = (_next + 1) % kReplyCacheSlots;
    s->used = true;
    memcpy(s->id, id, kAdminIdLen);
    s->counter = counter;
    s->at = now;
    s->len = (uint16_t)len;
    memcpy(s->frame, frame, len);
}

const uint8_t* ReplyCache::find(const uint8_t id[kAdminIdLen], uint64_t counter, uint32_t now,
                                size_t& len) const {
    for (const auto& e : _s) {
        if (!e.used || e.counter != counter || memcmp(e.id, id, kAdminIdLen) != 0) continue;
        if (now - e.at >= kReplyCacheMs) return nullptr;
        len = e.len;
        return e.frame;
    }
    return nullptr;
}

void ReplyCache::clear() {
    for (auto& e : _s) {
        e.used = false;
        memset(e.frame, 0, sizeof(e.frame));
    }
    _next = 0;
}

}  // namespace ezadmin
