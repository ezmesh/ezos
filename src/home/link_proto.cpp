#include "link_proto.h"

#include <cstring>

namespace ezlink {
namespace {

const uint8_t kMagic[4] = {'E', 'Z', 'H', 'L'};
const char kKeyLabel[] = "ezhome-link-v1";

void putU16(uint8_t* p, uint16_t v) {
    p[0] = (uint8_t)v;
    p[1] = (uint8_t)(v >> 8);
}

void putU32(uint8_t* p, uint32_t v) {
    for (int i = 0; i < 4; i++) p[i] = (uint8_t)(v >> (8 * i));
}

uint32_t getU32(const uint8_t* p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

}  // namespace

bool deriveKey(HmacFn hmac, const uint8_t* secret, size_t secretLen, uint8_t key[32]) {
    return hmac(secret, secretLen, (const uint8_t*)kKeyLabel, sizeof(kKeyLabel) - 1, key);
}

size_t encode(HmacFn hmac, const uint8_t key[32], uint8_t type, const uint8_t sender[kIdLen],
              uint32_t seq, const uint8_t* payload, size_t payloadLen, uint8_t* out, size_t cap) {
    if (payloadLen > kMaxPayload) return 0;
    size_t total = kHeaderLen + payloadLen + kTagLen;
    if (total > cap) return 0;
    memcpy(out, kMagic, 4);
    out[4] = kVersion;
    out[5] = type;
    memcpy(out + 6, sender, kIdLen);
    putU32(out + 14, seq);
    putU16(out + 18, (uint16_t)payloadLen);
    if (payloadLen > 0) memcpy(out + kHeaderLen, payload, payloadLen);
    uint8_t mac[32];
    if (!hmac(key, 32, out, kHeaderLen + payloadLen, mac)) return 0;
    memcpy(out + kHeaderLen + payloadLen, mac, kTagLen);
    return total;
}

Decode decode(HmacFn hmac, const uint8_t key[32], const uint8_t* buf, size_t len, Frame& out) {
    if (len < kHeaderLen + kTagLen) return Decode::Short;
    if (memcmp(buf, kMagic, 4) != 0) return Decode::BadMagic;
    if (buf[4] != kVersion) return Decode::BadVersion;
    size_t payloadLen = (size_t)buf[18] | ((size_t)buf[19] << 8);
    if (payloadLen > kMaxPayload || kHeaderLen + payloadLen + kTagLen != len) {
        return Decode::BadLength;
    }
    uint8_t mac[32];
    if (!hmac(key, 32, buf, kHeaderLen + payloadLen, mac)) return Decode::BadTag;
    uint8_t diff = 0;
    const uint8_t* tag = buf + kHeaderLen + payloadLen;
    for (size_t i = 0; i < kTagLen; i++) diff |= (uint8_t)(mac[i] ^ tag[i]);
    if (diff != 0) return Decode::BadTag;

    out.type = buf[5];
    memcpy(out.sender, buf + 6, kIdLen);
    out.seq = getU32(buf + 14);
    out.payload = buf + kHeaderLen;
    out.payloadLen = payloadLen;
    return Decode::Ok;
}

bool ReplayWindow::accept(uint32_t seq) {
    if (_hasFloor && seq <= _floor) return false;
    if (!_init) {
        _init = true;
        _max = seq;
        _bits = 1;
        return true;
    }
    if (seq > _max) {
        uint32_t shift = seq - _max;
        _bits = shift >= 64 ? 0 : (_bits << shift);
        _bits |= 1;
        _max = seq;
        return true;
    }
    uint32_t age = _max - seq;
    if (age >= 64) return false;
    uint64_t bit = (uint64_t)1 << age;
    if (_bits & bit) return false;
    _bits |= bit;
    return true;
}

bool TokenBucket::take(uint32_t nowMs) {
    const uint32_t cap = _burst * 1000;
    if (!_init) {
        _init = true;
        _last = nowMs;
        _milliTokens = cap;
    }
    uint32_t elapsed = nowMs - _last;
    _last = nowMs;
    uint64_t refill = (uint64_t)elapsed * _rate;
    uint64_t total = (uint64_t)_milliTokens + refill;
    _milliTokens = total > cap ? cap : (uint32_t)total;
    if (_milliTokens < 1000) return false;
    _milliTokens -= 1000;
    return true;
}

}  // namespace ezlink
