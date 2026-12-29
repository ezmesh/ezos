// Fuzzes the REQ / RESPONSE datagram codec (src/mesh/datagram.cpp): every
// parser on attacker bytes, then a build -> parse round trip of whatever
// parsed, which must reproduce the same fields.
#include "mesh/datagram.h"

#include <cassert>
#include <cstring>

using namespace datagram;

extern "C" int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size) {
    Envelope env;
    if (parseEnvelope(data, size, env)) {
        assert(env.sealed == data + 2 && env.sealedLen + 2 == size);
        assert((env.sealedLen - kMacSize) % kBlock == 0);
    }

    uint8_t buf[256];
    EzReq rq;
    if (parseEzReq(data, size, rq)) {
        assert(rq.type >= kEzTypeFirst && rq.type <= kEzTypeLast);
        assert(rq.data + rq.len <= data + size);
        if (rq.len <= kMaxReqData) {
            size_t n = buildEzReq(rq.tag, rq.type, rq.data, rq.len, buf, sizeof(buf));
            assert(n == kReqHdr + rq.len);
            EzReq back;
            assert(parseEzReq(buf, n, back));
            assert(back.tag == rq.tag && back.type == rq.type && back.len == rq.len);
            assert(memcmp(back.data, rq.data, rq.len) == 0);
        }
    }

    EzResp rs;
    if (parseEzResp(data, size, rs)) {
        assert(rs.data + rs.len <= data + size);
        size_t n = buildEzResp(rs.tag, rs.data, rs.len, buf, sizeof(buf));
        assert(n == kRespHdr + rs.len);
        EzResp back;
        assert(parseEzResp(buf, n, back) && back.tag == rs.tag && back.len == rs.len);
    }

    Caps caps;
    if (parseCaps(data, size, caps)) {
        size_t vl = strlen(caps.version);
        assert(vl <= kMaxVersion);
        for (size_t i = 0; i < vl; i++) assert(caps.version[i] >= 0x20 && caps.version[i] <= 0x7E);
        size_t n = buildCaps(caps.features, caps.version, buf, sizeof(buf));
        assert(n == 6 + vl);
        Caps back;
        assert(parseCaps(buf, n, back) && back.features == caps.features);
        assert(strcmp(back.version, caps.version) == 0);
    }
    return 0;
}
