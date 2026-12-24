// Relay spam filter, see spam_filter.h.
#include "spam_filter.h"

namespace spam {

namespace {

// Payload types whose first two bytes are [dest_hash][src_hash].
bool hasSrcDest(uint8_t t) {
    return t == PayloadType::REQ || t == PayloadType::RESPONSE || t == PayloadType::TXT_MSG ||
           t == PayloadType::PATH;
}

bool active(const Entry& e, uint32_t nowUnix) {
    // With the clock unset a timed entry stays in force: dropping a block
    // because the clock is unknown would be the surprising choice.
    return e.expires == 0 || nowUnix == 0 || nowUnix < e.expires;
}

void put32(uint8_t* p, uint32_t v) {
    p[0] = (uint8_t)v; p[1] = (uint8_t)(v >> 8); p[2] = (uint8_t)(v >> 16); p[3] = (uint8_t)(v >> 24);
}
uint32_t get32(const uint8_t* p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

}  // namespace

const char* verdictName(Verdict v) {
    switch (v) {
        case Verdict::Pass: return "pass";
        case Verdict::Malformed: return "malformed";
        case Verdict::Blocked: return "blocked";
        case Verdict::NotAllowed: return "not_allowed";
        case Verdict::AdvertRate: return "advert_rate";
        case Verdict::SourceRate: return "source_rate";
        default: return "?";
    }
}

size_t minPayload(uint8_t t) {
    switch (t) {
        case PayloadType::REQ:
        case PayloadType::RESPONSE:
        case PayloadType::TXT_MSG:
        case PayloadType::PATH: return 4;          // dest, src, MAC:2
        case PayloadType::ACK: return 4;           // CRC:4
        case PayloadType::ADVERT: return 32 + 4 + 64;
        case PayloadType::GRP_TXT:
        case PayloadType::GRP_DATA: return 3;      // channel hash, MAC:2
        case PayloadType::ANON_REQ: return 1 + 32 + 2;
        default: return 0;
    }
}

Verdict Filter::check(const MeshPacket& p, uint32_t nowMs, uint32_t nowUnix) {
    _ctr.checked++;
    Verdict v = decide(p, nowMs, nowUnix);
    if (v != Verdict::Pass) _ctr.dropped[(size_t)v]++;
    return v;
}

const Entry* Filter::match(bool allow, const uint8_t* key, size_t keyLen, uint32_t nowUnix) const {
    for (size_t i = 0; i < _n; i++) {
        const Entry& e = _e[i];
        if (e.allow != allow || !active(e, nowUnix)) continue;
        size_t n = e.keyLen < keyLen ? e.keyLen : keyLen;
        if (n && memcmp(e.key, key, n) == 0) return &e;
    }
    return nullptr;
}

bool Filter::hashListed(bool allow, uint8_t h, uint32_t nowUnix) const {
    return match(allow, &h, 1, nowUnix) != nullptr;
}

bool Filter::blockHit(const uint8_t* key, size_t keyLen, bool fullKeyHits, bool shortHits,
                      uint32_t nowUnix) const {
    for (size_t i = 0; i < _n; i++) {
        const Entry& e = _e[i];
        if (e.allow || !active(e, nowUnix)) continue;
        if (!(e.keyLen == PUB_KEY_SIZE ? fullKeyHits : shortHits)) continue;
        size_t n = e.keyLen < keyLen ? e.keyLen : keyLen;
        if (n && memcmp(e.key, key, n) == 0) return true;
    }
    return false;
}

Verdict Filter::decide(const MeshPacket& p, uint32_t nowMs, uint32_t nowUnix) {
    const uint8_t t = p.getPayloadType();
    if (_cfg.dropMalformed && p.payloadLen < minPayload(t)) return Verdict::Malformed;

    const bool advert = t == PayloadType::ADVERT && p.payloadLen >= PUB_KEY_SIZE;
    const bool sd = hasSrcDest(t) && p.payloadLen >= 2;
    const bool chan = t == PayloadType::GRP_TXT || t == PayloadType::GRP_DATA;
    const uint8_t hs = p.pathHashSize ? p.pathHashSize : 1;
    // First relay of a FLOOD (the node next to the originator). A DIRECT
    // path is the route ahead, so it says nothing about the source.
    const uint8_t rt = p.getRouteType();
    const bool hasHop = (rt == RouteType::FLOOD || rt == RouteType::TRANSPORT_FLOOD) && p.pathLen >= hs;

    if (_cfg.mode == Mode::Block) {
        if (advert) {
            // Full key: exact. A 1..3-byte entry blocks every key with that
            // prefix, unless the prefix is a trusted node's.
            if (blockHit(p.payload, PUB_KEY_SIZE, true, !isTrusted(p.payload[0]), nowUnix))
                return Verdict::Blocked;
        }
        // src_hash is one byte: act only when no trusted or allowed node
        // shares it, so blocking one node cannot silence a contact.
        if (sd && hashListed(false, p.payload[1], nowUnix) && !isTrusted(p.payload[1]) &&
            !hashListed(true, p.payload[1], nowUnix)) {
            return Verdict::Blocked;
        }
        if (hasHop) {
            // A path-hash entry names a relay: drop what it relays first.
            // A pubkey entry matches the hash too, but only when no trusted
            // node shares the hash prefix.
            if (blockHit(p.path, hs, !isTrusted(p.path[0]), true, nowUnix)) return Verdict::Blocked;
        }
    } else if (_cfg.mode == Mode::Allow) {
        bool ok;
        if (advert) {
            ok = match(true, p.payload, PUB_KEY_SIZE, nowUnix) || isTrusted(p.payload[0]);
        } else if (sd) {
            ok = hashListed(true, p.payload[0], nowUnix) || hashListed(true, p.payload[1], nowUnix) ||
                 isTrusted(p.payload[0]) || isTrusted(p.payload[1]);
        } else if (t == PayloadType::ANON_REQ && p.payloadLen >= 1 + PUB_KEY_SIZE) {
            ok = hashListed(true, p.payload[0], nowUnix) || isTrusted(p.payload[0]) ||
                 match(true, p.payload + 1, PUB_KEY_SIZE, nowUnix) || isTrusted(p.payload[1]);
        } else if (chan) {
            switch (_cfg.chan) {
                case ChanPolicy::All: ok = true; break;
                case ChanPolicy::None: ok = false; break;
                default:
                    ok = hasHop && (match(true, p.path, hs, nowUnix) || isTrusted(p.path[0]));
                    break;
            }
        } else {
            // ACK, TRACE, CONTROL, MULTIPART: nothing to attribute, small,
            // and ACKs are what make allowed DMs complete. Relay them.
            ok = true;
        }
        if (!ok) return Verdict::NotAllowed;
    }

    if (advert && _cfg.advertBurst &&
        !take('A', p.payload, kBucketKey, _cfg.advertBurst, (uint32_t)_cfg.advertRefillS * 1000u, nowMs)) {
        return Verdict::AdvertRate;
    }
    if (!advert && _cfg.srcBurst && _cfg.srcPerMin) {
        uint32_t refill = 60000u / _cfg.srcPerMin;
        bool limited = true;
        if (sd) {
            limited = !isTrusted(p.payload[1]) &&
                      !take('S', p.payload + 1, 1, _cfg.srcBurst, refill, nowMs);
        } else if (hasHop) {
            limited = !isTrusted(p.path[0]) && !take('P', p.path, hs, _cfg.srcBurst, refill, nowMs);
        } else {
            limited = false;
        }
        if (limited) return Verdict::SourceRate;
    }
    return Verdict::Pass;
}

bool Filter::take(uint8_t tag, const uint8_t* key, size_t keyLen, uint32_t burst, uint32_t refillMs,
                  uint32_t nowMs) {
    uint8_t k[kBucketKey] = {tag};
    size_t n = keyLen < kBucketKey - 1 ? keyLen : kBucketKey - 1;
    memcpy(k + 1, key, n);
    Bucket* b = nullptr;
    Bucket* oldest = &_b[0];
    for (auto& c : _b) {
        if (c.used && memcmp(c.key, k, kBucketKey) == 0) { b = &c; break; }
        if (!c.used) { oldest = &c; continue; }
        if (oldest->used && (uint32_t)(nowMs - c.lastMs) > (uint32_t)(nowMs - oldest->lastMs)) oldest = &c;
    }
    const uint32_t full = burst * 1000u;
    if (!b) {
        // Evicting the least recently used source gives it a full bucket
        // again later; with 32 slots that only matters under a key flood.
        b = oldest;
        memcpy(b->key, k, kBucketKey);
        b->used = true;
        b->milliTokens = full;
        b->lastMs = nowMs;
    } else if (refillMs) {
        uint64_t add = (uint64_t)(uint32_t)(nowMs - b->lastMs) * 1000u / refillMs;
        uint64_t m = b->milliTokens + add;
        b->milliTokens = m > full ? full : (uint32_t)m;
        // Advance only by the time actually converted, so slow refills
        // are not lost to rounding on frequent checks.
        if (add) b->lastMs += (uint32_t)(add * refillMs / 1000u);
        if (b->milliTokens == full) b->lastMs = nowMs;
    }
    if (b->milliTokens < 1000) return false;
    b->milliTokens -= 1000;
    return true;
}

bool Filter::add(const uint8_t* key, size_t keyLen, bool allow, uint32_t hours, uint32_t nowUnix) {
    if (!key || !(keyLen == PUB_KEY_SIZE || (keyLen >= 1 && keyLen <= MAX_PATH_HASH_SIZE))) return false;
    if (hours && !nowUnix) return false;
    uint32_t exp = hours ? nowUnix + hours * 3600u : 0;
    remove(key, keyLen);
    if (_n >= kMaxEntries) {
        expire(nowUnix);
        if (_n >= kMaxEntries) return false;
    }
    Entry& e = _e[_n++];
    memset(&e, 0, sizeof(e));
    memcpy(e.key, key, keyLen);
    e.keyLen = (uint8_t)keyLen;
    e.allow = allow;
    e.expires = exp;
    return true;
}

bool Filter::remove(const uint8_t* key, size_t keyLen) {
    for (size_t i = 0; i < _n; i++) {
        if (_e[i].keyLen == keyLen && memcmp(_e[i].key, key, keyLen) == 0) {
            _e[i] = _e[--_n];
            return true;
        }
    }
    return false;
}

void Filter::clear(bool allow) {
    size_t w = 0;
    for (size_t i = 0; i < _n; i++) if (_e[i].allow != allow) _e[w++] = _e[i];
    _n = w;
}

size_t Filter::count(bool allow) const {
    size_t c = 0;
    for (size_t i = 0; i < _n; i++) c += _e[i].allow == allow;
    return c;
}

size_t Filter::expire(uint32_t nowUnix) {
    if (!nowUnix) return 0;
    size_t w = 0, gone = 0;
    for (size_t i = 0; i < _n; i++) {
        if (_e[i].expires && nowUnix >= _e[i].expires) { gone++; continue; }
        _e[w++] = _e[i];
    }
    _n = w;
    return gone;
}

size_t Filter::trustedCount() const {
    size_t c = 0;
    for (uint8_t b : _trusted) for (; b; b &= (uint8_t)(b - 1)) c++;
    return c;
}

size_t Filter::serialize(uint8_t* out, size_t cap) const {
    size_t need = 12;
    for (size_t i = 0; i < _n; i++) need += 5 + _e[i].keyLen;
    if (!out || cap < need) return 0;
    out[0] = 'S'; out[1] = 'F'; out[2] = 1;
    out[3] = (uint8_t)_cfg.mode;
    out[4] = (uint8_t)_cfg.chan;
    out[5] = _cfg.dropMalformed ? 1 : 0;
    out[6] = _cfg.advertBurst;
    out[7] = (uint8_t)_cfg.advertRefillS;
    out[8] = (uint8_t)(_cfg.advertRefillS >> 8);
    out[9] = _cfg.srcBurst;
    out[10] = _cfg.srcPerMin;
    out[11] = (uint8_t)_n;
    size_t o = 12;
    for (size_t i = 0; i < _n; i++) {
        out[o++] = (uint8_t)(_e[i].keyLen | (_e[i].allow ? 0x80 : 0));
        put32(out + o, _e[i].expires);
        o += 4;
        memcpy(out + o, _e[i].key, _e[i].keyLen);
        o += _e[i].keyLen;
    }
    return o;
}

bool Filter::deserialize(const uint8_t* in, size_t len) {
    if (!in || len < 12 || in[0] != 'S' || in[1] != 'F' || in[2] != 1) return false;
    if (in[3] > (uint8_t)Mode::Allow || in[4] > (uint8_t)ChanPolicy::FirstHop) return false;
    size_t n = in[11];
    if (n > kMaxEntries) return false;
    Entry tmp[kMaxEntries] = {};
    size_t o = 12;
    for (size_t i = 0; i < n; i++) {
        if (o + 5 > len) return false;
        uint8_t kl = in[o] & 0x7F;
        if (!(kl == PUB_KEY_SIZE || (kl >= 1 && kl <= MAX_PATH_HASH_SIZE))) return false;
        if (o + 5 + kl > len) return false;
        tmp[i].allow = in[o] & 0x80;
        tmp[i].keyLen = kl;
        tmp[i].expires = get32(in + o + 1);
        memcpy(tmp[i].key, in + o + 5, kl);
        o += 5 + kl;
    }
    if (o != len) return false;
    _cfg.mode = (Mode)in[3];
    _cfg.chan = (ChanPolicy)in[4];
    _cfg.dropMalformed = in[5] & 1;
    _cfg.advertBurst = in[6];
    _cfg.advertRefillS = (uint16_t)(in[7] | (in[8] << 8));
    _cfg.srcBurst = in[9];
    _cfg.srcPerMin = in[10];
    memcpy(_e, tmp, sizeof(tmp));
    _n = n;
    return true;
}

Filter& instance() {
    static Filter f;
    return f;
}

}  // namespace spam
