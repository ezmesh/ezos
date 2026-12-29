// Relay spam filter, see spam_filter.h.
#include "spam_filter.h"
#include <initializer_list>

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
        case Verdict::Name: return "name";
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

    if (nameRuleHit(p) >= 0) return Verdict::Name;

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
    const bool v2 = _names.count() || _texts.count();
    if (v2) {
        need += 2;
        for (size_t i = 0; i < _names.count(); i++) need += 1 + strlen(_names.at(i));
        for (size_t i = 0; i < _texts.count(); i++) need += 1 + strlen(_texts.at(i));
    }
    if (!out || cap < need) return 0;
    out[0] = 'S'; out[1] = 'F'; out[2] = v2 ? 2 : 1;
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
    if (v2) {
        for (const RuleList* r : {&_names, &_texts}) {
            out[o++] = (uint8_t)r->count();
            for (size_t i = 0; i < r->count(); i++) {
                size_t l = strlen(r->at(i));
                out[o++] = (uint8_t)l;
                memcpy(out + o, r->at(i), l);
                o += l;
            }
        }
    }
    return o;
}

bool Filter::deserialize(const uint8_t* in, size_t len) {
    if (!in || len < 12 || in[0] != 'S' || in[1] != 'F' || (in[2] != 1 && in[2] != 2)) return false;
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
    RuleList names(RuleKind::Name), texts(RuleKind::Text);
    if (in[2] == 2) {
        for (RuleList* r : {&names, &texts}) {
            if (o >= len || in[o] > r->capacity()) return false;
            size_t nn = in[o++];
            for (size_t i = 0; i < nn; i++) {
                if (o >= len) return false;
                size_t l = in[o++];
                if (o + l > len || !r->add((const char*)in + o, l)) return false;
                o += l;
            }
        }
    }
    if (o != len) return false;
    _names = names;
    _texts = texts;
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

// ---------------------------------------------------------------------------
// Sender-name rules

namespace {

char lower(char c) { return c >= 'A' && c <= 'Z' ? (char)(c - 'A' + 'a') : c; }
bool isSpace(char c) { return c == ' ' || c == '\t' || c == '\r' || c == '\n'; }

bool sameFold(const char* a, const char* b, size_t n) {
    for (size_t i = 0; i < n; i++) if (lower(a[i]) != lower(b[i])) return false;
    return true;
}

}  // namespace

bool validNameRule(const char* rule, size_t len) {
    if (!rule || len == 0 || len > kMaxNameLen) return false;
    for (size_t i = 0; i < len; i++) {
        if (rule[i] < 0x20 || rule[i] > 0x7E) return false;
        // '#' only as the final "digits follow" marker.
        if (rule[i] == '#' && i != len - 1) return false;
    }
    if (rule[0] == ' ' || rule[len - 1] == ' ') return false;
    if (rule[len - 1] == '#' && (len < 2 || rule[len - 2] == ' ')) return false;
    return true;
}

bool nameRuleMatches(const char* rule, size_t ruleLen, const char* name, size_t nameLen) {
    if (!rule || !name || !ruleLen) return false;
    while (nameLen && isSpace(name[0])) { name++; nameLen--; }
    while (nameLen && isSpace(name[nameLen - 1])) nameLen--;
    if (rule[ruleLen - 1] != '#') return nameLen == ruleLen && sameFold(rule, name, ruleLen);
    size_t pre = ruleLen - 1;
    if (nameLen <= pre || !sameFold(rule, name, pre)) return false;
    for (size_t i = pre; i < nameLen; i++) if (name[i] < '0' || name[i] > '9') return false;
    return true;
}

bool validTextRule(const char* rule, size_t len) {
    if (!rule || len == 0 || len > kMaxTextLen) return false;
    size_t stars = 0, solid = 0, quotes = 0;
    for (size_t i = 0; i < len; i++) {
        char c = rule[i];
        if (c < 0x20 || c > 0x7E) return false;
        if (c == '*') stars++;
        else if (c == '"') quotes++;
        else if (c != ' ') solid++;
    }
    if (rule[0] == ' ' || rule[len - 1] == ' ') return false;
    if (stars > 2 || solid < 2) return false;
    if (quotes) {
        if (quotes != 2 || rule[0] != '"' || rule[len - 1] != '"') return false;
        if (rule[1] == ' ' || rule[len - 2] == ' ') return false;
    }
    return true;
}

size_t foldText(const char* in, size_t len, char* out, size_t cap) {
    // U+00C0..U+00FF base letters; '\0' = drop (multiply, divide, thorn).
    static const char kLatin1[] =
        "aaaaaaaceeeeiiii" "dnooooo\0ouuuuy\0s"   // C0..DF
        "aaaaaaaceeeeiiii" "dnooooo\0ouuuuy\0y";  // E0..FF
    size_t o = 0;
    const uint8_t* s = (const uint8_t*)in;
    for (size_t i = 0; i < len && o < cap;) {
        uint8_t c = s[i];
        if (c < 0x80) {
            out[o++] = (c >= 'A' && c <= 'Z') ? (char)(c - 'A' + 'a') : (char)c;
            i++;
            continue;
        }
        if ((c == 0xC3) && i + 1 < len && (s[i + 1] & 0xC0) == 0x80) {
            char b = kLatin1[(s[i + 1] & 0x3F)];
            if (b) out[o++] = b;
            i += 2;
            continue;
        }
        // Any other non-ASCII byte (other code points, emoji, stray
        // continuation bytes) is dropped.
        i++;
    }
    return o;
}

namespace {

bool wordChar(char c) {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_';
}

// Pattern p (lowercase ASCII, '*' = any run) anchored at t[i]. With
// `word`, the match must end on a word boundary. Recursion depth is the
// pattern length; '*' branches are bounded by the two-star limit.
bool globAt(const char* p, size_t pl, const char* t, size_t tl, size_t i, bool word) {
    while (pl) {
        if (*p == '*') {
            while (pl && *p == '*') { p++; pl--; }
            for (size_t j = i; j <= tl; j++) {
                if (globAt(p, pl, t, tl, j, word)) return true;
            }
            return false;
        }
        if (i >= tl || lower(*p) != t[i]) return false;
        p++; pl--; i++;
    }
    return !word || i == tl || !wordChar(t[i]);
}

}  // namespace

bool textRuleMatches(const char* rule, size_t ruleLen, const char* t, size_t tl) {
    if (!rule || !ruleLen || !t) return false;
    bool word = rule[0] == '"';
    const char* p = rule;
    size_t pl = ruleLen;
    if (word) { p++; pl -= 2; }
    for (size_t i = 0; i <= tl; i++) {
        if (word && i > 0 && wordChar(t[i - 1])) continue;
        if (globAt(p, pl, t, tl, i, word)) return true;
    }
    return false;
}

bool RuleList::valid(const char* rule, size_t len) const {
    return _kind == RuleKind::Name ? validNameRule(rule, len) : validTextRule(rule, len);
}

int RuleList::find(const char* rule, size_t len) const {
    for (size_t i = 0; i < _n; i++) {
        if (strlen(_r[i]) == len && sameFold(_r[i], rule, len)) return (int)i;
    }
    return -1;
}

bool RuleList::add(const char* rule, size_t len) {
    if (!valid(rule, len)) return false;
    int i = find(rule, len);
    if (i < 0) {
        if (_n >= capacity()) return false;
        i = (int)_n++;
    }
    memcpy(_r[i], rule, len);
    _r[i][len] = 0;
    return true;
}

bool RuleList::remove(const char* rule, size_t len) {
    int i = find(rule, len);
    if (i < 0) return false;
    if ((size_t)i != _n - 1) memcpy(_r[i], _r[_n - 1], sizeof(_r[i]));
    _n--;
    return true;
}

int RuleList::match(const char* s, size_t len) const {
    if (!_n) return -1;
    if (_kind == RuleKind::Name) {
        for (size_t i = 0; i < _n; i++) {
            if (nameRuleMatches(_r[i], strlen(_r[i]), s, len)) return (int)i;
        }
        return -1;
    }
    char folded[MAX_PACKET_PAYLOAD];
    size_t fl = foldText(s, len, folded, sizeof(folded));
    for (size_t i = 0; i < _n; i++) {
        if (textRuleMatches(_r[i], strlen(_r[i]), folded, fl)) return (int)i;
    }
    return -1;
}

bool channelParts(const uint8_t* plain, size_t len, const char*& name, size_t& nameLen,
                  const char*& body, size_t& bodyLen) {
    if (!plain || len <= 5) return false;
    const char* s = (const char*)plain + 5;
    size_t n = strnlen(s, len - 5);
    for (size_t i = 0; i + 1 < n; i++) {
        if (s[i] == ':' && s[i + 1] == ' ') {
            name = s;
            nameLen = i;
            body = s + i + 2;
            bodyLen = n - i - 2;
            return i > 0;
        }
    }
    return false;
}

bool channelSender(const uint8_t* plain, size_t len, const char*& name, size_t& nameLen) {
    const char* body;
    size_t bl;
    return channelParts(plain, len, name, nameLen, body, bl);
}

bool Filter::chanRuleHit(const char* name, size_t nameLen, const char* body, size_t bodyLen) const {
    return _names.match(name, nameLen) >= 0 || _texts.match(body, bodyLen) >= 0;
}

void Filter::setChanKeys(const ChanKey* keys, size_t n) {
    if (n > kMaxChanKeys) n = kMaxChanKeys;
    if (n) memcpy(_keys, keys, n * sizeof(ChanKey));
    _nKeys = n;
}

int Filter::nameRuleHit(const MeshPacket& p) const {
    if (p.getPayloadType() != PayloadType::GRP_TXT || !(_names.count() || _texts.count()) || !_decrypt)
        return -1;
    if (p.payloadLen < 1 + 2 + 16) return -1;
    for (size_t k = 0; k < _nKeys; k++) {
        if (_keys[k].hash != p.payload[0]) continue;
        uint8_t plain[MAX_PACKET_PAYLOAD];
        size_t n = _decrypt(_keys[k].key, p.payload + 1, p.payloadLen - 1, plain);
        if (!n) continue;  // hash collision: another channel's key
        const char *name, *body;
        size_t nl, bl;
        if (!channelParts(plain, n, name, nl, body, bl)) return -1;
        return chanRuleHit(name, nl, body, bl) ? 0 : -1;
    }
    return -1;
}

Filter& instance() {
    static Filter f;
    return f;
}

}  // namespace spam
