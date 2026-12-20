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
