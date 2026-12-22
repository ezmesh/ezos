// Host test for src/mesh/companion_proto: frame sizes and field offsets of
// the MeshCore companion frames shared by the home node (TCP) and the
// T-Deck (BLE). Offsets follow upstream examples/companion_radio/MyMesh.cpp.
#include <cassert>
#include <cstdio>
#include <cstring>

#include "mesh/companion_proto.h"

using namespace companion_proto;

static uint32_t u32(const uint8_t* p) { return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24; }

int main() {
    uint8_t f[kMaxFrame];

    Contact c = {};
    for (int i = 0; i < 32; i++) c.pub[i] = (uint8_t)i;
    c.type = 2;
    c.outPathLen = kOutPathUnknown;
    strcpy(c.name, "Bob");
    c.lastAdvert = 0x11223344;
    c.latE6 = -1;
    c.lonE6 = 5;
    c.lastMod = 7;
    size_t n = encodeContact(RESP_CONTACT, c, f);
    assert(n == 1 + 32 + 3 + 64 + 32 + 16);
    assert(f[0] == RESP_CONTACT && f[1] == 0 && f[32] == 31 && f[33] == 2 && f[35] == 0xFF);
    assert(!strcmp((const char*)f + 100, "Bob"));
    assert(u32(f + 132) == 0x11223344 && u32(f + 136) == 0xFFFFFFFF && u32(f + 140) == 5);
    assert(u32(f + 144) == 7);

    SelfInfo s = {};
    s.advType = 1; s.txPower = 22; s.maxTxPower = 22;
    s.freqKhz = 869618; s.bwHz = 62500; s.sf = 7; s.cr = 5; s.name = "node";
    n = encodeSelfInfo(s, f);
    assert(n == 58 + 4 && f[0] == RESP_SELF_INFO);
    assert(u32(f + 48) == 869618 && u32(f + 52) == 62500 && f[56] == 7 && f[57] == 5);
    assert(!memcmp(f + 58, "node", 4));

    DeviceInfo d = {};
    d.maxContactsHalf = 32; d.maxChannels = 8; d.blePin = 123456;
    d.buildDate = "Dec 22 2026"; d.model = "M"; d.version = "V"; d.repeat = 1;
    n = encodeDeviceInfo(d, f);
    assert(n == 4 + 4 + 12 + 40 + 20 + 2);
    assert(f[1] == kFirmwareVerCode && u32(f + 4) == 123456 && f[8 + 12] == 'M' && f[80] == 1);

    uint8_t prefix[6] = {1, 2, 3, 4, 5, 6};
    uint8_t big[300];
    memset(big, 'x', sizeof(big));
    n = encodeContactMsg(-8, prefix, 0xFF, 0, 99, big, sizeof(big), f);
    assert(n == kMaxFrame);  // text truncated to the frame
    assert(f[0] == RESP_CONTACT_MSG_RECV_V3 && f[1] == 0xF8 && f[4] == 1 && f[10] == 0xFF);
    assert(u32(f + 12) == 99 && f[16] == 'x');
    n = encodeChannelMsg(0, 3, 2, 0, 5, (const uint8_t*)"a: b", 4, f);
    assert(n == 11 + 4 && f[4] == 3 && f[5] == 2 && u32(f + 7) == 5);

    assert(encodeSent(true, 0xABCD, 1000, f) == 10 && f[1] == 1 && u32(f + 2) == 0xABCD);
    assert(encodeSendConfirmed(1, 2, f) == 9 && f[0] == PUSH_SEND_CONFIRMED);
    uint8_t key[16] = {9};
    assert(encodeChannelInfo(1, "Public", key, f) == 50 && f[34] == 9 && !strcmp((char*)f + 2, "Public"));
    assert(encodeBattAndStorage(3900, 1, 2, f) == 11 && (f[1] | f[2] << 8) == 3900);
    assert(encodeCodeU32(RESP_CURR_TIME, 42, f) == 5 && u32(f + 1) == 42);
    assert(encodeErr(ERR_NOT_FOUND, f) == 2 && f[1] == ERR_NOT_FOUND);
    assert(encodePathLen(6, 2) == (0x40 | 3));
    puts("companion_proto: ok");
    return 0;
}
