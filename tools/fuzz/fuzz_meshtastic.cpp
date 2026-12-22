// Fuzzes the Meshtastic wire format (src/mesh/meshtastic_wire.cpp): the
// header, Data, User and Position parsers and openFrame() on attacker
// bytes. The cipher is replaced by a keyless XOR stream so the fuzzer can
// reach the protobuf parsers through the "decrypt" step; build -> parse
// round trips of whatever parsed must reproduce the same fields.
#include "mesh/meshtastic_wire.h"

#include <cassert>
#include <cstring>

namespace {

bool xorCtr(const uint8_t*, size_t, const uint8_t iv[16], const uint8_t* in, uint8_t* out, size_t len) {
    for (size_t i = 0; i < len; i++) out[i] = in[i] ^ iv[i % 16];
    return true;
}

}  // namespace

extern "C" int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size) {
    mt::Header h;
    if (mt::parseHeader(data, size, h)) {
        uint8_t hdr[mt::kHeaderLen];
        mt::writeHeader(h, hdr);
        assert(memcmp(hdr, data, mt::kHeaderLen) == 0);
        int hops = mt::hopsAway(h, false);
        assert(hops >= -1 && hops <= 7);
    }

    mt::Data d;
    if (mt::parseData(data, size, d)) {
        assert(d.portnum != 0);
        assert(d.payloadLen == 0 || (d.payload >= data && d.payload + d.payloadLen <= data + size));
        uint8_t buf[600];
        size_t n = mt::buildData(d, buf, sizeof(buf));
        if (n) {
            mt::Data back;
            assert(mt::parseData(buf, n, back));
            assert(back.portnum == d.portnum && back.payloadLen == d.payloadLen);
            assert(back.requestId == d.requestId && back.wantResponse == d.wantResponse);
            assert(d.payloadLen == 0 || memcmp(back.payload, d.payload, d.payloadLen) == 0);
        }
    }

    mt::User u;
    if (mt::parseUser(data, size, u)) {
        assert(strlen(u.id) < sizeof(u.id) && strlen(u.longName) < sizeof(u.longName));
        assert(strlen(u.shortName) < sizeof(u.shortName));
        uint8_t buf[160];
        size_t n = mt::buildUser(u, buf, sizeof(buf));
        mt::User back;
        if (n) assert(mt::parseUser(buf, n, back) && strcmp(back.longName, u.longName) == 0);
    }

    mt::Position p;
    mt::parsePosition(data, size, p);

    // First byte picks a key length, the rest is the frame. Two channels
    // share the header's hash so both the "first channel fails, second
    // opens" and the "none opens" paths are reachable.
    if (size >= 1) {
        static const uint8_t key[32] = {1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16};
        size_t keyLen = (data[0] & 3) == 0 ? 0 : (data[0] & 3) == 1 ? 16 : 32;
        const uint8_t* frame = data + 1;
        size_t len = size - 1;
        mt::Header fh;
        if (mt::parseHeader(frame, len, fh)) {
            char name[2] = {(char)(fh.channel ^ mt::channelHash("", key, keyLen)), 0};
            mt::Channel chans[2] = {{name[0] ? name : "", key, keyLen}, {"LongFast", key, keyLen}};
            uint8_t plain[mt::kMaxBody];
            mt::Data fd;
            mt::Header oh;
            int idx = mt::openFrame(frame, len, oh, chans, 2, xorCtr, plain, fd);
            assert(idx >= -1 && idx < 2);
            if (idx >= 0) {
                assert(fd.payloadLen == 0 || (fd.payload >= plain && fd.payload + fd.payloadLen <= plain + sizeof(plain)));
                uint8_t out[mt::kMaxFrame];
                size_t n = mt::sealFrame(oh, chans[idx], fd, xorCtr, out, sizeof(out));
                if (n) {
                    mt::Header rh;
                    mt::Data rd;
                    uint8_t plain2[mt::kMaxBody];
                    assert(mt::openFrame(out, n, rh, chans, 2, xorCtr, plain2, rd) >= 0);
                    assert(rd.portnum == fd.portnum && rd.payloadLen == fd.payloadLen);
                }
            }
        }
    }
    return 0;
}
