#include "meshtastic_wire.h"

#include <cmath>
#include <cstring>

namespace mt {

// src/mesh/Channels.h `defaultpsk`.
static const uint8_t kDefaultPsk[16] = {0xd4, 0xf1, 0xbb, 0x3a, 0x20, 0x29, 0x07, 0x59,
                                        0xf0, 0xbc, 0xff, 0xab, 0xcf, 0x4e, 0x69, 0x01};

const Preset kPresets[] = {
    {"LongFast", 250.0f, 11, 5},   {"LongSlow", 125.0f, 12, 8},   {"LongMod", 125.0f, 11, 8},
    {"LongTurbo", 500.0f, 11, 8},  {"MediumSlow", 250.0f, 10, 5}, {"MediumFast", 250.0f, 9, 5},
    {"ShortSlow", 250.0f, 8, 5},   {"ShortFast", 250.0f, 7, 5},   {"ShortTurbo", 500.0f, 7, 5},
};
const size_t kPresetCount = sizeof(kPresets) / sizeof(kPresets[0]);

const Region kRegions[] = {
    {"EU_868", 869.4f, 869.65f}, {"EU_433", 433.0f, 434.0f}, {"US", 902.0f, 928.0f},
    {"ANZ", 915.0f, 928.0f},     {"CN", 470.0f, 510.0f},     {"JP", 920.5f, 923.5f},
    {"KR", 920.0f, 923.0f},      {"TW", 920.0f, 925.0f},     {"IN", 865.0f, 867.0f},
    {"RU", 868.7f, 869.2f},      {"NZ_865", 864.0f, 868.0f}, {"BR_902", 902.0f, 907.5f},
};
const size_t kRegionCount = sizeof(kRegions) / sizeof(kRegions[0]);

const Preset* findPreset(const char* name) {
    if (!name) return nullptr;
    for (size_t i = 0; i < kPresetCount; i++)
        if (strcmp(kPresets[i].name, name) == 0) return &kPresets[i];
    return nullptr;
}

const Region* findRegion(const char* name) {
    if (!name) return nullptr;
    for (size_t i = 0; i < kRegionCount; i++)
        if (strcmp(kRegions[i].name, name) == 0) return &kRegions[i];
    return nullptr;
}

uint32_t djb2(const char* text) {
    uint32_t h = 5381;
    for (const unsigned char* p = reinterpret_cast<const unsigned char*>(text); *p; p++)
        h = ((h << 5) + h) + *p;
    return h;
}

bool frequencySlot(const Region& region, const Preset& preset, const char* channelName, Slot& out) {
    float bwMhz = preset.bwKhz / 1000.0f;
    float width = region.endMhz - region.startMhz;
    if (bwMhz > width + 0.001f) return false;
    uint32_t count = (uint32_t)lroundf(width / bwMhz);
    if (count == 0) return false;
    const char* hashOf = (channelName && *channelName) ? channelName : preset.name;
    uint32_t slot = djb2(hashOf) % count;
    out.slot = slot + 1;
    out.count = count;
    out.mhz = region.startMhz + bwMhz / 2.0f + (float)slot * bwMhz;
    return true;
}

static uint32_t rd32(const uint8_t* p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}
static void wr32(uint8_t* p, uint32_t v) {
    p[0] = (uint8_t)v; p[1] = (uint8_t)(v >> 8); p[2] = (uint8_t)(v >> 16); p[3] = (uint8_t)(v >> 24);
}

bool parseHeader(const uint8_t* frame, size_t len, Header& out) {
    if (!frame || len < kHeaderLen) return false;
    out.to = rd32(frame);
    out.from = rd32(frame + 4);
    out.id = rd32(frame + 8);
    uint8_t flags = frame[12];
    out.hopLimit = flags & 0x07;
    out.wantAck = (flags & 0x08) != 0;
    out.viaMqtt = (flags & 0x10) != 0;
    out.hopStart = (flags & 0xE0) >> 5;
    out.channel = frame[13];
    out.nextHop = frame[14];
    out.relayNode = frame[15];
    return true;
}

void writeHeader(const Header& h, uint8_t out[kHeaderLen]) {
    wr32(out, h.to);
    wr32(out + 4, h.from);
    wr32(out + 8, h.id);
    out[12] = (uint8_t)((h.hopLimit & 0x07) | (h.wantAck ? 0x08 : 0) | (h.viaMqtt ? 0x10 : 0) |
                        ((h.hopStart << 5) & 0xE0));
    out[13] = h.channel;
    out[14] = h.nextHop;
    out[15] = h.relayNode;
}

int hopsAway(const Header& h, bool hasBitfield) {
    if (h.hopStart == 0 && !hasBitfield) return -1;
    if (h.hopStart < h.hopLimit) return -1;
    return h.hopStart - h.hopLimit;
}

size_t expandPsk(const uint8_t* psk, size_t pskLen, uint8_t key[32], bool* ok) {
    if (ok) *ok = true;
    memset(key, 0, 32);
    if (pskLen == 0) return 0;
    if (pskLen > 32 || !psk) {
        if (ok) *ok = false;
        return 0;
    }
    if (pskLen == 1) {
        if (psk[0] == 0) return 0;
        memcpy(key, kDefaultPsk, 16);
        key[15] = (uint8_t)(key[15] + psk[0] - 1);
        return 16;
    }
    memcpy(key, psk, pskLen);
    return pskLen <= 16 ? 16 : 32;
}

static uint8_t xorHash(const uint8_t* p, size_t len) {
    uint8_t h = 0;
    for (size_t i = 0; i < len; i++) h ^= p[i];
    return h;
}

uint8_t channelHash(const char* name, const uint8_t* key, size_t keyLen) {
    uint8_t h = xorHash(reinterpret_cast<const uint8_t*>(name), strlen(name));
    return h ^ xorHash(key, keyLen);
}

bool isPublicKey(const uint8_t* key, size_t keyLen) {
    return keyLen == 16 && memcmp(key, kDefaultPsk, 15) == 0;
}

void nonce(uint32_t packetId, uint32_t from, uint8_t out[16]) {
    memset(out, 0, 16);
    wr32(out, packetId);
    wr32(out + 8, from);
}

// ---- protobuf wire helpers ----

namespace {

struct Reader {
    const uint8_t* p;
    size_t len;
    size_t i = 0;
    bool varint(uint64_t& v) {
        v = 0;
        for (int shift = 0; shift < 64; shift += 7) {
            if (i >= len) return false;
            uint8_t b = p[i++];
            v |= (uint64_t)(b & 0x7F) << shift;
            if (!(b & 0x80)) return true;
        }
        return false;
    }
};

struct Field {
    uint32_t number;
    uint8_t wire;
    uint64_t value;        // wire 0, 1, 5
    const uint8_t* bytes;  // wire 2
    size_t bytesLen;
};

// Reads the next field. Returns 1 on a field, 0 at the clean end, -1 on
// malformed input (including the deprecated group wire types).
int next(Reader& r, Field& f) {
    if (r.i >= r.len) return 0;
    uint64_t tag;
    if (!r.varint(tag)) return -1;
    if (tag >> 3 == 0 || tag >> 3 > 0x1FFFFFFF) return -1;
    f.number = (uint32_t)(tag >> 3);
    f.wire = (uint8_t)(tag & 7);
    f.value = 0;
    f.bytes = nullptr;
    f.bytesLen = 0;
    switch (f.wire) {
        case 0:
            return r.varint(f.value) ? 1 : -1;
        case 1:
            if (r.len - r.i < 8) return -1;
            f.value = (uint64_t)rd32(r.p + r.i) | ((uint64_t)rd32(r.p + r.i + 4) << 32);
            r.i += 8;
            return 1;
        case 2: {
            uint64_t n;
            if (!r.varint(n) || n > r.len - r.i) return -1;
            f.bytes = r.p + r.i;
            f.bytesLen = (size_t)n;
            r.i += (size_t)n;
            return 1;
        }
        case 5:
            if (r.len - r.i < 4) return -1;
            f.value = rd32(r.p + r.i);
            r.i += 4;
            return 1;
        default:
            return -1;
    }
}

struct Writer {
    uint8_t* p;
    size_t cap;
    size_t n = 0;
    bool ok = true;
    void byte(uint8_t b) {
        if (n < cap) p[n++] = b; else ok = false;
    }
    void varint(uint64_t v) {
        while (v >= 0x80) { byte((uint8_t)(v | 0x80)); v >>= 7; }
        byte((uint8_t)v);
    }
    void tagVarint(uint32_t field, uint64_t v) { varint((uint64_t)field << 3); varint(v); }
    void tagFixed32(uint32_t field, uint32_t v) {
        varint(((uint64_t)field << 3) | 5);
        for (int i = 0; i < 4; i++) byte((uint8_t)(v >> (8 * i)));
    }
    void tagBytes(uint32_t field, const uint8_t* b, size_t len) {
        varint(((uint64_t)field << 3) | 2);
        varint(len);
        for (size_t i = 0; i < len; i++) byte(b[i]);
    }
};

void copyStr(char* dst, size_t cap, const Field& f) {
    size_t n = f.bytesLen < cap - 1 ? f.bytesLen : cap - 1;
    memcpy(dst, f.bytes, n);
    dst[n] = 0;
}

}  // namespace

bool parseData(const uint8_t* buf, size_t len, Data& out) {
    out = Data();
    if (!buf || len == 0) return false;
    Reader r{buf, len};
    Field f;
    int st;
    while ((st = next(r, f)) == 1) {
        // A field with the wrong wire type is malformed for our purposes:
        // random plaintext from a wrong key must not pass as a message.
        switch (f.number) {
            case 1: if (f.wire != 0) return false; out.portnum = (uint32_t)f.value; break;
            case 2: if (f.wire != 2) return false; out.payload = f.bytes; out.payloadLen = f.bytesLen; break;
            case 3: if (f.wire != 0) return false; out.wantResponse = f.value != 0; break;
            case 4: if (f.wire != 5) return false; out.dest = (uint32_t)f.value; break;
            case 5: if (f.wire != 5) return false; out.source = (uint32_t)f.value; break;
            case 6: if (f.wire != 5) return false; out.requestId = (uint32_t)f.value; break;
            case 7: if (f.wire != 5) return false; out.replyId = (uint32_t)f.value; break;
            case 8: if (f.wire != 5) return false; out.emoji = (uint32_t)f.value; break;
            case 9: if (f.wire != 0) return false; out.hasBitfield = true; out.bitfield = (uint32_t)f.value; break;
            default: break;  // unknown fields are skipped, as protobuf requires
        }
    }
    if (st != 0) return false;
    return out.portnum != 0;
}

size_t buildData(const Data& d, uint8_t* out, size_t cap) {
    Writer w{out, cap};
    w.tagVarint(1, d.portnum);
    w.tagBytes(2, d.payload, d.payloadLen);
    if (d.wantResponse) w.tagVarint(3, 1);
    if (d.dest) w.tagFixed32(4, d.dest);
    if (d.source) w.tagFixed32(5, d.source);
    if (d.requestId) w.tagFixed32(6, d.requestId);
    if (d.replyId) w.tagFixed32(7, d.replyId);
    if (d.emoji) w.tagFixed32(8, d.emoji);
    if (d.hasBitfield) w.tagVarint(9, d.bitfield);
    return w.ok ? w.n : 0;
}

bool parseUser(const uint8_t* buf, size_t len, User& out) {
    out = User();
    if (!buf && len) return false;
    Reader r{buf, len};
    Field f;
    int st;
    while ((st = next(r, f)) == 1) {
        switch (f.number) {
            case 1: if (f.wire != 2) return false; copyStr(out.id, sizeof(out.id), f); break;
            case 2: if (f.wire != 2) return false; copyStr(out.longName, sizeof(out.longName), f); break;
            case 3: if (f.wire != 2) return false; copyStr(out.shortName, sizeof(out.shortName), f); break;
            case 5: if (f.wire != 0) return false; out.hwModel = (uint32_t)f.value; break;
            case 7: if (f.wire != 0) return false; out.role = (uint32_t)f.value; break;
            case 8:
                if (f.wire != 2) return false;
                out.hasPublicKey = f.bytesLen == 32;
                if (out.hasPublicKey) memcpy(out.publicKey, f.bytes, 32);
                break;
            default: break;
        }
    }
    return st == 0;
}

size_t buildUser(const User& u, uint8_t* out, size_t cap) {
    Writer w{out, cap};
    w.tagBytes(1, reinterpret_cast<const uint8_t*>(u.id), strlen(u.id));
    w.tagBytes(2, reinterpret_cast<const uint8_t*>(u.longName), strlen(u.longName));
    w.tagBytes(3, reinterpret_cast<const uint8_t*>(u.shortName), strlen(u.shortName));
    if (u.hwModel) w.tagVarint(5, u.hwModel);
    if (u.role) w.tagVarint(7, u.role);
    if (u.hasPublicKey) w.tagBytes(8, u.publicKey, 32);
    return w.ok ? w.n : 0;
}

bool parsePosition(const uint8_t* buf, size_t len, Position& out) {
    out = Position();
    if (!buf && len) return false;
    Reader r{buf, len};
    Field f;
    int st;
    while ((st = next(r, f)) == 1) {
        switch (f.number) {
            case 1: if (f.wire != 5) return false; out.hasLat = true; out.latI = (int32_t)(uint32_t)f.value; break;
            case 2: if (f.wire != 5) return false; out.hasLon = true; out.lonI = (int32_t)(uint32_t)f.value; break;
            case 3: if (f.wire != 0) return false; out.hasAlt = true; out.altM = (int32_t)(uint32_t)f.value; break;
            case 4: if (f.wire != 5) return false; out.time = (uint32_t)f.value; break;
            default: break;
        }
    }
    return st == 0;
}

size_t buildRoutingAck(uint8_t* out, size_t cap) {
    // Routing.error_reason (field 3, varint) = NONE (0). Upstream encodes
    // the zero explicitly because the field sits in a oneof.
    if (cap < 2) return 0;
    out[0] = 0x18;
    out[1] = 0x00;
    return 2;
}

int openFrame(const uint8_t* frame, size_t len, const Header& h,
              const Channel* channels, size_t count, CtrFn ctr,
              uint8_t* plain, Data& data) {
    if (!frame || len <= kHeaderLen || len > kMaxFrame) return -1;
    const uint8_t* body = frame + kHeaderLen;
    size_t bodyLen = len - kHeaderLen;
    uint8_t iv[16];
    nonce(h.id, h.from, iv);
    for (size_t i = 0; i < count; i++) {
        const Channel& ch = channels[i];
        if (!ch.name || channelHash(ch.name, ch.key, ch.keyLen) != h.channel) continue;
        if (ch.keyLen == 0) {
            memcpy(plain, body, bodyLen);
        } else if (!ctr || !ctr(ch.key, ch.keyLen, iv, body, plain, bodyLen)) {
            continue;
        }
        if (parseData(plain, bodyLen, data)) return (int)i;
    }
    return -1;
}

size_t sealFrame(Header h, const Channel& ch, const Data& data, CtrFn ctr,
                 uint8_t* out, size_t cap) {
    if (!ch.name || cap < kHeaderLen) return 0;
    if (cap > kMaxFrame) cap = kMaxFrame;
    size_t bodyLen = buildData(data, out + kHeaderLen, cap - kHeaderLen);
    if (bodyLen == 0) return 0;
    h.channel = channelHash(ch.name, ch.key, ch.keyLen);
    writeHeader(h, out);
    if (ch.keyLen != 0) {
        uint8_t iv[16];
        nonce(h.id, h.from, iv);
        if (!ctr || !ctr(ch.key, ch.keyLen, iv, out + kHeaderLen, out + kHeaderLen, bodyLen)) return 0;
    }
    return kHeaderLen + bodyLen;
}

void pkiNonce(uint32_t packetId, uint32_t from, uint32_t extraNonce, uint8_t out[13]) {
    for (int i = 0; i < 4; i++) {
        out[i] = (uint8_t)(packetId >> (8 * i));
        out[4 + i] = (uint8_t)(extraNonce >> (8 * i));
        out[8 + i] = (uint8_t)(from >> (8 * i));
    }
    out[12] = 0;
}

size_t sealPkiFrame(Header h, const uint8_t key[32], uint32_t extraNonce, const Data& data,
                    CcmFn ccm, uint8_t* out, size_t cap) {
    if (!ccm || !key || cap < kHeaderLen + kPkiOverhead) return 0;
    if (cap > kMaxFrame) cap = kMaxFrame;
    uint8_t plain[kMaxBody];
    size_t n = buildData(data, plain, cap - kHeaderLen - kPkiOverhead);
    if (n == 0) return 0;
    h.channel = 0;
    writeHeader(h, out);
    uint8_t nonce13[13];
    pkiNonce(h.id, h.from, extraNonce, nonce13);
    uint8_t* body = out + kHeaderLen;
    if (!ccm(true, key, nonce13, plain, n, body, body + n)) return 0;
    for (int i = 0; i < 4; i++) body[n + 8 + i] = (uint8_t)(extraNonce >> (8 * i));
    return kHeaderLen + n + kPkiOverhead;
}

bool openPkiFrame(const uint8_t* frame, size_t len, const Header& h, const uint8_t key[32],
                  CcmFn ccm, uint8_t* plain, Data& data) {
    if (!frame || !ccm || !key || h.channel != 0) return false;
    if (len > kMaxFrame || len <= kHeaderLen + kPkiOverhead) return false;
    const uint8_t* body = frame + kHeaderLen;
    size_t n = len - kHeaderLen - kPkiOverhead;
    uint8_t tag[8];
    memcpy(tag, body + n, 8);
    uint32_t extra = rd32(body + n + 8);
    uint8_t nonce13[13];
    pkiNonce(h.id, h.from, extra, nonce13);
    if (!ccm(false, key, nonce13, body, n, plain, tag)) return false;
    return parseData(plain, n, data);
}

bool Dedup::seen(uint32_t from, uint32_t id) {
    for (size_t i = 0; i < _used; i++)
        if (_ring[i].from == from && _ring[i].id == id) return true;
    _ring[_next] = {from, id};
    _next = (_next + 1) % kSize;
    if (_used < kSize) _used++;
    return false;
}

void Dedup::clear() {
    _next = 0;
    _used = 0;
}

}  // namespace mt
