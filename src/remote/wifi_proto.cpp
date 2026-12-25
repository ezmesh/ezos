#include "wifi_proto.h"

#include <cstring>

namespace ezremote {
namespace {

void putHdr(uint8_t* p, uint8_t type) {
    p[0] = kMagic0;
    p[1] = kMagic1;
    p[2] = kVersion;
    p[3] = type;
}

// Zero key material in a way the compiler cannot drop as a dead store.
void secureWipe(void* p, size_t n) {
    for (volatile uint8_t* q = static_cast<uint8_t*>(p); n--; ) *q++ = 0;
}

bool hdrOk(const uint8_t* p, uint8_t type) {
    return p[0] == kMagic0 && p[1] == kMagic1 && p[2] == kVersion && p[3] == type;
}

}  // namespace

bool parseHelloC(const uint8_t* body, size_t len, HelloC& out) {
    if (len != kHelloCLen || !hdrOk(body, kTypeHelloC)) return false;
    out.mode = body[4];
    if (out.mode != kModeSession && out.mode != kModePair) return false;
    memcpy(out.hostPub, body + 5, 32);
    memcpy(out.nonce, body + 37, kNonceLen);
    return true;
}

size_t buildHelloC(const HelloC& h, uint8_t* out, size_t cap) {
    if (cap < kHelloCLen) return 0;
    putHdr(out, kTypeHelloC);
    out[4] = h.mode;
    memcpy(out + 5, h.hostPub, 32);
    memcpy(out + 37, h.nonce, kNonceLen);
    return kHelloCLen;
}

size_t buildHelloS(const uint8_t devPub[32], const uint8_t nonce[kNonceLen], uint8_t* out,
                   size_t cap) {
    if (cap < kHelloSLen) return 0;
    putHdr(out, kTypeHelloS);
    memcpy(out + 4, devPub, 32);
    memcpy(out + 36, nonce, kNonceLen);
    return kHelloSLen;
}

bool parseHelloS(const uint8_t* body, size_t len, uint8_t devPub[32],
                 uint8_t nonce[kNonceLen]) {
    if (len != kHelloSLen || !hdrOk(body, kTypeHelloS)) return false;
    memcpy(devPub, body + 4, 32);
    memcpy(nonce, body + 36, kNonceLen);
    return true;
}

bool deriveKeys(const Crypto& c, const uint8_t shared[32], const uint8_t hostPub[32],
                const uint8_t devPub[32], const uint8_t clientNonce[kNonceLen],
                const uint8_t serverNonce[kNonceLen], SessionKeys& out) {
    static const char kLabel[] = "ezremote-v1";
    constexpr size_t L = sizeof(kLabel) - 1;
    uint8_t buf[L + 32 * 3 + kNonceLen * 2];
    uint8_t* p = buf;
    memcpy(p, kLabel, L); p += L;
    memcpy(p, shared, 32); p += 32;
    memcpy(p, hostPub, 32); p += 32;
    memcpy(p, devPub, 32); p += 32;
    memcpy(p, clientNonce, kNonceLen); p += kNonceLen;
    memcpy(p, serverNonce, kNonceLen);
    uint8_t h[32];
    bool ok = c.sha256(buf, sizeof(buf), h);
    if (ok) {
        memcpy(out.c2s, h, 16);
        memcpy(out.s2c, h + 16, 16);
    }
    secureWipe(buf, sizeof(buf));
    secureWipe(h, sizeof(h));
    return ok;
}

bool pairCommit(const Crypto& c, const uint8_t reveal[kNonceLen], uint8_t out[kNonceLen]) {
    static const char kLabel[] = "ezremote-pair-c1";
    constexpr size_t L = sizeof(kLabel) - 1;
    uint8_t buf[L + kNonceLen];
    memcpy(buf, kLabel, L);
    memcpy(buf + L, reveal, kNonceLen);
    uint8_t h[32];
    if (!c.sha256(buf, sizeof(buf), h)) return false;
    memcpy(out, h, kNonceLen);
    return true;
}

uint32_t confirmCode(const Crypto& c, const uint8_t devPub[32], const uint8_t hostPub[32],
                     const uint8_t serverNonce[kNonceLen], const uint8_t reveal[kNonceLen]) {
    static const char kLabel[] = "ezremote-pair-v2";
    constexpr size_t L = sizeof(kLabel) - 1;
    uint8_t buf[L + 64 + 2 * kNonceLen];
    uint8_t* p = buf;
    memcpy(p, kLabel, L); p += L;
    memcpy(p, devPub, 32); p += 32;
    memcpy(p, hostPub, 32); p += 32;
    memcpy(p, serverNonce, kNonceLen); p += kNonceLen;
    memcpy(p, reveal, kNonceLen);
    uint8_t h[32] = {};
    c.sha256(buf, sizeof(buf), h);
    uint32_t v = ((uint32_t)h[0] << 24) | ((uint32_t)h[1] << 16) | ((uint32_t)h[2] << 8) | h[3];
    return v % 1000000u;
}

size_t RecordReader::feed(const uint8_t* data, size_t len) {
    size_t i = 0;
    while (i < len) {
        switch (_state) {
            case State::Len0:
                _len = data[i++];
                _state = State::Len1;
                break;
            case State::Len1:
                _len |= (size_t)data[i++] << 8;
                if (_len == 0 || _len > kMaxRecord) {
                    _state = State::Error;
                    return i;
                }
                _pos = 0;
                _state = State::Body;
                break;
            case State::Body: {
                size_t n = len - i;
                if (n > _len - _pos) n = _len - _pos;
                memcpy(_buf + _pos, data + i, n);
                _pos += n;
                i += n;
                if (_pos == _len) {
                    _state = State::Ready;
                    return i;
                }
                break;
            }
            case State::Ready:
            case State::Error:
                return i;
        }
    }
    return i;
}

void RecordReader::next() {
    if (_state == State::Ready) _state = State::Len0;
}

void RecordReader::reset() {
    _state = State::Len0;
    _len = _pos = 0;
}

void Channel::init(const Crypto* c, const uint8_t key[16], bool clientToServer) {
    _c = c;
    memcpy(_key, key, 16);
    static const uint8_t kC2S[4] = {'C', '2', 'S', 0};
    static const uint8_t kS2C[4] = {'S', '2', 'C', 0};
    memcpy(_dir, clientToServer ? kC2S : kS2C, 4);
    _ctr = 0;
    _dead = false;
}

void Channel::nonce(uint8_t out[12]) const {
    memcpy(out, _dir, 4);
    for (int i = 0; i < 8; i++) out[4 + i] = (uint8_t)(_ctr >> (8 * i));
}

size_t Channel::seal(const uint8_t* plain, size_t plainLen, uint8_t* out, size_t cap) {
    if (_dead || plainLen == 0 || plainLen > kMaxPlain) return 0;
    size_t body = plainLen + kTagLen;
    if (cap < 2 + body) return 0;
    out[0] = (uint8_t)body;
    out[1] = (uint8_t)(body >> 8);
    uint8_t n[12];
    nonce(n);
    if (!_c->gcmEncrypt(_key, n, out, 2, plain, plainLen, out + 2)) return 0;
    _ctr++;
    return 2 + body;
}

bool Channel::open(const uint8_t* body, size_t bodyLen, uint8_t* plain, size_t& plainLen) {
    if (_dead) return false;
    if (bodyLen <= kTagLen || bodyLen > kMaxRecord) {
        _dead = true;
        return false;
    }
    uint8_t aad[2] = {(uint8_t)bodyLen, (uint8_t)(bodyLen >> 8)};
    uint8_t n[12];
    nonce(n);
    if (!_c->gcmDecrypt(_key, n, aad, 2, body, bodyLen, plain)) {
        _dead = true;
        return false;
    }
    plainLen = bodyLen - kTagLen;
    _ctr++;
    return true;
}

void Channel::wipe() {
    memset(_key, 0, sizeof(_key));
    _ctr = 0;
    _dead = true;
}

bool HostList::contains(const uint8_t pub[32]) const {
    for (size_t i = 0; i < _count; i++) {
        if (memcmp(_pub[i], pub, 32) == 0) return true;
    }
    return false;
}

bool HostList::add(const uint8_t pub[32]) {
    if (contains(pub)) return true;
    if (_count >= kMaxHosts) return false;
    memcpy(_pub[_count++], pub, 32);
    return true;
}

bool HostList::remove(size_t i) {
    if (i >= _count) return false;
    for (size_t j = i + 1; j < _count; j++) memcpy(_pub[j - 1], _pub[j], 32);
    _count--;
    return true;
}

size_t HostList::serialize(uint8_t out[kHostBlobLen]) const {
    out[0] = (uint8_t)_count;
    for (size_t i = 0; i < _count; i++) memcpy(out + 1 + 32 * i, _pub[i], 32);
    return 1 + 32 * _count;
}

bool HostList::deserialize(const uint8_t* buf, size_t len) {
    _count = 0;
    if (len < 1 || buf[0] > kMaxHosts || len != 1 + 32 * (size_t)buf[0]) return false;
    for (size_t i = 0; i < buf[0]; i++) memcpy(_pub[i], buf + 1 + 32 * i, 32);
    _count = buf[0];
    return true;
}

bool isLanAddress(uint32_t a) {
    uint8_t b0 = a >> 24, b1 = (a >> 16) & 0xFF;
    if (b0 == 10) return true;
    if (b0 == 172 && (b1 & 0xF0) == 16) return true;
    if (b0 == 192 && b1 == 168) return true;
    if (b0 == 169 && b1 == 254) return true;
    return false;
}

}  // namespace ezremote
