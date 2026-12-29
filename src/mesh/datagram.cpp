#include "datagram.h"

#include <cstring>

namespace datagram {

namespace {
uint32_t rd32(const uint8_t* p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}
void wr32(uint8_t* p, uint32_t v) {
    p[0] = v & 0xFF;
    p[1] = (v >> 8) & 0xFF;
    p[2] = (v >> 16) & 0xFF;
    p[3] = (v >> 24) & 0xFF;
}
}  // namespace

bool parseEnvelope(const uint8_t* p, size_t n, Envelope& out) {
    if (!p || n < kEnvelopeHdr + kMacSize + kBlock || n > kMaxPayload) return false;
    size_t ct = n - kEnvelopeHdr - kMacSize;
    if (ct % kBlock != 0) return false;
    out.dest = p[0];
    out.src = p[1];
    out.sealed = p + kEnvelopeHdr;
    out.sealedLen = n - kEnvelopeHdr;
    return true;
}

size_t buildEzReq(uint32_t tag, uint8_t type, const uint8_t* data, size_t len, uint8_t* out,
                  size_t cap) {
    if (type < kEzTypeFirst || type > kEzTypeLast) return 0;
    if (len > kMaxReqData || kReqHdr + len > cap || (len > 0 && !data)) return 0;
    wr32(out, tag);
    out[4] = type;
    out[5] = (uint8_t)len;
    if (len) memcpy(out + kReqHdr, data, len);
    return kReqHdr + len;
}

bool parseEzReq(const uint8_t* plain, size_t n, EzReq& out) {
    if (!plain || n < kReqHdr) return false;
    uint8_t type = plain[4];
    if (type < kEzTypeFirst || type > kEzTypeLast) return false;
    size_t len = plain[5];
    if (kReqHdr + len > n) return false;
    out.tag = rd32(plain);
    out.type = type;
    out.data = plain + kReqHdr;
    out.len = len;
    return true;
}

size_t buildEzResp(uint32_t tag, const uint8_t* data, size_t len, uint8_t* out, size_t cap) {
    if (len > kMaxRespData || kRespHdr + len > cap || (len > 0 && !data)) return 0;
    wr32(out, tag);
    out[4] = (uint8_t)len;
    if (len) memcpy(out + kRespHdr, data, len);
    return kRespHdr + len;
}

bool parseEzResp(const uint8_t* plain, size_t n, EzResp& out) {
    if (!plain || n < kRespHdr) return false;
    size_t len = plain[4];
    if (len > kMaxRespData || kRespHdr + len > n) return false;
    out.tag = rd32(plain);
    out.data = plain + kRespHdr;
    out.len = len;
    return true;
}

ReqExt parseReqExt(const uint8_t* plain, size_t n, const EzReq& rq) {
    ReqExt e{false, 0};
    size_t o = (size_t)(rq.data - plain) + rq.len;
    if (!plain || o >= n) return e;
    uint8_t ext = plain[o];
    e.multi = (ext & kReqExtMulti) != 0;
    if ((ext & kReqExtMask) && o + 3 <= n) e.mask = (uint16_t)(plain[o + 1] | (plain[o + 2] << 8));
    return e;
}

size_t buildEzReqExt(uint32_t tag, uint8_t type, const uint8_t* data, size_t len, bool multi,
                     uint16_t mask, uint8_t* out, size_t cap) {
    size_t n = buildEzReq(tag, type, data, len, out, cap);
    if (n == 0) return 0;
    uint8_t ext = (multi ? kReqExtMulti : 0) | (mask ? kReqExtMask : 0);
    if (ext == 0) return n;
    size_t need = n + 1 + (mask ? 2 : 0);
    if (need > cap || need > kMaxPlain) return 0;
    out[n++] = ext;
    if (mask) {
        out[n++] = mask & 0xFF;
        out[n++] = mask >> 8;
    }
    return n;
}

size_t partCount(size_t len) {
    size_t parts = len == 0 ? 1 : (len + kMaxPartData - 1) / kMaxPartData;
    return parts <= kMaxParts ? parts : 0;
}

size_t buildEzRespPart(uint32_t tag, const uint8_t* reply, size_t replyLen, size_t idx,
                       uint8_t* out, size_t cap) {
    size_t total = partCount(replyLen);
    if (total == 0 || idx >= total) return 0;
    size_t off = idx * kMaxPartData;
    size_t len = replyLen - off < kMaxPartData ? replyLen - off : kMaxPartData;
    size_t n = buildEzResp(tag, reply + off, len, out, cap);
    if (n == 0 || n + kRespPartTrailer > cap) return 0;
    out[n++] = kRespExtPart;
    out[n++] = (uint8_t)idx;
    out[n++] = (uint8_t)total;
    return n;
}

RespPart parseRespPart(const uint8_t* plain, size_t n, const EzResp& r) {
    RespPart p{false, 0, 0};
    size_t o = (size_t)(r.data - plain) + r.len;
    if (!plain || o + kRespPartTrailer > n || plain[o] != kRespExtPart) return p;
    if (plain[o + 2] == 0 || plain[o + 2] > kMaxParts || plain[o + 1] >= plain[o + 2]) return p;
    p.present = true;
    p.idx = plain[o + 1];
    p.total = plain[o + 2];
    return p;
}

size_t buildCaps(uint32_t features, const char* version, uint8_t* out, size_t cap) {
    size_t vl = version ? strnlen(version, kMaxVersion) : 0;
    if (6 + vl > cap) return 0;
    for (size_t i = 0; i < vl; i++) {
        if (version[i] < 0x20 || version[i] > 0x7E) return 0;
    }
    out[0] = kCapsProto;
    wr32(out + 1, features);
    out[5] = (uint8_t)vl;
    if (vl) memcpy(out + 6, version, vl);
    return 6 + vl;
}

bool parseCaps(const uint8_t* p, size_t n, Caps& out) {
    if (!p || n < 6 || p[0] == 0) return false;
    size_t vl = p[5];
    if (vl > kMaxVersion || 6 + vl > n) return false;
    out.proto = p[0];
    out.features = rd32(p + 1);
    for (size_t i = 0; i < vl; i++) {
        uint8_t c = p[6 + i];
        out.version[i] = (c >= 0x20 && c <= 0x7E) ? (char)c : '?';
    }
    out.version[vl] = 0;
    return true;
}

}  // namespace datagram
