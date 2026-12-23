// Host tests for src/mesh/spam_filter.h. Packet layouts follow the
// MeshCore payload formats listed at the top of that header.
#include <cstdio>
#include <cstring>

#include "mesh/spam_filter.h"

static int g_fail = 0;
#define CHECK(c) do { if (!(c)) { printf("FAIL %s:%d %s\n", __FILE__, __LINE__, #c); g_fail++; } } while (0)

using spam::Verdict;

static MeshPacket pkt(uint8_t route, uint8_t type, size_t len, uint8_t fill) {
    MeshPacket p;
    memset(&p, 0, sizeof(p));
    p.setRouteType(route);
    p.setPayloadType(type);
    p.pathHashSize = 1;
    p.payloadLen = len;
    memset(p.payload, fill, len);
    return p;
}
static MeshPacket advert(uint8_t k0) {
    MeshPacket p = pkt(RouteType::FLOOD, PayloadType::ADVERT, 110, 0x11);
    p.payload[0] = k0;
    return p;
}
static MeshPacket dm(uint8_t dest, uint8_t src) {
    MeshPacket p = pkt(RouteType::FLOOD, PayloadType::TXT_MSG, 20, 0x22);
    p.payload[0] = dest;
    p.payload[1] = src;
    return p;
}
static MeshPacket chan(uint8_t firstHop, uint8_t hops) {
    MeshPacket p = pkt(RouteType::FLOOD, PayloadType::GRP_TXT, 20, 0x33);
    p.pathLen = hops;
    for (uint8_t i = 0; i < hops; i++) p.path[i] = (uint8_t)(firstHop + i);
    return p;
}

static void testMalformed() {
    spam::Filter f;
    f.config().advertBurst = 0;
    CHECK(f.check(pkt(RouteType::FLOOD, PayloadType::ADVERT, 99, 1), 0, 0) == Verdict::Malformed);
    CHECK(f.check(pkt(RouteType::FLOOD, PayloadType::TXT_MSG, 3, 1), 0, 0) == Verdict::Malformed);
    CHECK(f.check(pkt(RouteType::FLOOD, PayloadType::TXT_MSG, 4, 1), 0, 0) == Verdict::Pass);
    CHECK(f.check(pkt(RouteType::FLOOD, PayloadType::CONTROL, 0, 1), 0, 0) == Verdict::Pass);
    f.config().dropMalformed = false;
    CHECK(f.check(pkt(RouteType::FLOOD, PayloadType::ADVERT, 99, 1), 0, 0) == Verdict::Pass);
    CHECK(f.counters().checked == 5);
    CHECK(f.counters().dropped[(size_t)Verdict::Malformed] == 2);
}

static void testBlock() {
    spam::Filter f;
    f.config().advertBurst = 0;
    uint8_t key[32];
    memset(key, 0x11, 32);
    key[0] = 0xA1;
    // Off mode ignores the list.
    CHECK(f.add(key, 32, false, 0, 0));
    CHECK(f.check(advert(0xA1), 0, 0) == Verdict::Pass);
    f.config().mode = spam::Mode::Block;
    CHECK(f.check(advert(0xA1), 0, 0) == Verdict::Blocked);
    CHECK(f.check(advert(0xA2), 0, 0) == Verdict::Pass);
    // A different key with the same first byte is not the blocked node.
    MeshPacket other = advert(0xA1);
    other.payload[5] = 0x99;
    CHECK(f.check(other, 0, 0) == Verdict::Pass);
    // DMs from its hash are dropped, to it are not.
    CHECK(f.check(dm(0x05, 0xA1), 0, 0) == Verdict::Blocked);
    CHECK(f.check(dm(0xA1, 0x05), 0, 0) == Verdict::Pass);
    // ... unless a trusted node (contact) shares the hash.
    f.trustHash(0xA1);
    CHECK(f.check(dm(0x05, 0xA1), 0, 0) == Verdict::Pass);
    CHECK(f.check(advert(0xA1), 0, 0) == Verdict::Blocked);  // full key still exact
    // Path hash entry: drops floods first relayed by that hash.
    uint8_t ph = 0x40;
    CHECK(f.add(&ph, 1, false, 0, 0));
    CHECK(f.check(chan(0x40, 3), 0, 0) == Verdict::Blocked);
    CHECK(f.check(chan(0x3F, 3), 0, 0) == Verdict::Pass);  // 0x40 only as 2nd hop
    CHECK(f.check(chan(0x40, 0), 0, 0) == Verdict::Pass);
    // A 1-byte entry blocks ADVERT prefixes too.
    CHECK(f.check(advert(0x40), 0, 0) == Verdict::Blocked);
    CHECK(f.remove(&ph, 1));
    CHECK(f.check(advert(0x40), 0, 0) == Verdict::Pass);
    CHECK(!f.remove(&ph, 1));
}

// A short entry listed before a full key with the same trusted prefix must
// not hide the full-key entry (seen on hardware: `block f7`, then
// `block <F7A575... pubkey>`, and the ADVERT was relayed).
static void testShortEntryDoesNotShadowFullKey() {
    spam::Filter f;
    f.config().advertBurst = 0;
    f.config().mode = spam::Mode::Block;
    uint8_t key[32];
    memset(key, 0x11, 32);
    key[0] = 0xA1;
    uint8_t a1 = 0xA1;
    f.trustHash(0xA1);
    CHECK(f.add(&a1, 1, false, 0, 0));
    CHECK(f.add(key, 32, false, 0, 0));
    CHECK(f.check(advert(0xA1), 0, 0) == Verdict::Blocked);
    // Path side, reverse order: the full-key entry for a trusted relay is
    // skipped, but a 1-byte entry for the same relay still blocks.
    CHECK(f.check(chan(0xA1, 3), 0, 0) == Verdict::Blocked);
    CHECK(f.remove(&a1, 1));
    CHECK(f.check(chan(0xA1, 3), 0, 0) == Verdict::Pass);
}

static void testExpiry() {
    spam::Filter f;
    f.config().advertBurst = 0;
    f.config().mode = spam::Mode::Block;
    uint8_t k = 0x77;
    CHECK(!f.add(&k, 1, false, 2, 0));  // timed entry needs a clock
    CHECK(f.add(&k, 1, false, 2, 1000000));
    CHECK(f.at(0).expires == 1000000 + 7200);
    CHECK(f.check(advert(0x77), 0, 1000000 + 7199) == Verdict::Blocked);
    CHECK(f.check(advert(0x77), 0, 0) == Verdict::Blocked);  // clock lost: still in force
    CHECK(f.check(advert(0x77), 0, 1000000 + 7200) == Verdict::Pass);
    CHECK(f.expire(1000000 + 7200) == 1);
    CHECK(f.count() == 0);
    // Cap.
    for (int i = 0; i < (int)spam::kMaxEntries; i++) {
        uint8_t kk[2] = {(uint8_t)i, 1};
        CHECK(f.add(kk, 2, false, 0, 0));
    }
    uint8_t extra[2] = {0xFF, 0xFF};
    CHECK(!f.add(extra, 2, false, 0, 0));
    uint8_t bad[4] = {};
    CHECK(!f.add(bad, 4, false, 0, 0));
}

static void testAllow() {
    spam::Filter f;
    f.config().advertBurst = 0;
    f.config().mode = spam::Mode::Allow;
    uint8_t key[32];
    memset(key, 0x11, 32);
    key[0] = 0xB0;
    CHECK(f.add(key, 32, true, 0, 0));
    CHECK(f.check(advert(0xB0), 0, 0) == Verdict::Pass);
    CHECK(f.check(advert(0xB1), 0, 0) == Verdict::NotAllowed);
    CHECK(f.check(dm(0xB0, 0x01), 0, 0) == Verdict::Pass);  // to an allowed node
    CHECK(f.check(dm(0x01, 0xB0), 0, 0) == Verdict::Pass);  // from one
    CHECK(f.check(dm(0x01, 0x02), 0, 0) == Verdict::NotAllowed);
    f.trustHash(0x02);  // owner / admin
    CHECK(f.check(dm(0x01, 0x02), 0, 0) == Verdict::Pass);
    CHECK(f.check(advert(0x02), 0, 0) == Verdict::Pass);
    // ACKs and other unattributable types pass.
    CHECK(f.check(pkt(RouteType::FLOOD, PayloadType::ACK, 4, 0), 0, 0) == Verdict::Pass);
    // Channel policy.
    CHECK(f.check(chan(0x50, 2), 0, 0) == Verdict::Pass);
    f.config().chan = spam::ChanPolicy::None;
    CHECK(f.check(chan(0xB0, 2), 0, 0) == Verdict::NotAllowed);
    f.config().chan = spam::ChanPolicy::FirstHop;
    CHECK(f.check(chan(0xB0, 2), 0, 0) == Verdict::Pass);
    CHECK(f.check(chan(0x50, 2), 0, 0) == Verdict::NotAllowed);
    CHECK(f.check(chan(0xB0, 0), 0, 0) == Verdict::NotAllowed);  // no relay yet: unknown
    // Block entries do not count as allowed.
    uint8_t blk = 0x50;
    CHECK(f.add(&blk, 1, false, 0, 0));
    CHECK(f.check(chan(0x50, 2), 0, 0) == Verdict::NotAllowed);
    CHECK(f.count(true) == 1 && f.count(false) == 1);
    f.clear(true);
    CHECK(f.count(true) == 0 && f.count(false) == 1);
}

static void testAdvertRate() {
    spam::Filter f;  // defaults: burst 4, one per 600 s
    uint32_t t = 5000;
    for (int i = 0; i < 4; i++) CHECK(f.check(advert(0xC0), t, 0) == Verdict::Pass);
    CHECK(f.check(advert(0xC0), t, 0) == Verdict::AdvertRate);
    CHECK(f.check(advert(0xC1), t, 0) == Verdict::Pass);  // other key, own bucket
    t += 599000;
    CHECK(f.check(advert(0xC0), t, 0) == Verdict::AdvertRate);
    t += 1000;
    CHECK(f.check(advert(0xC0), t, 0) == Verdict::Pass);
    CHECK(f.check(advert(0xC0), t, 0) == Verdict::AdvertRate);
    // Refill across a millis() wrap.
    spam::Filter g;
    uint32_t w = 0xFFFFFFFFu - 1000;
    for (int i = 0; i < 4; i++) g.check(advert(0xC0), w, 0);
    CHECK(g.check(advert(0xC0), w, 0) == Verdict::AdvertRate);
    CHECK(g.check(advert(0xC0), w + 600000u, 0) == Verdict::Pass);
    // Rate limits apply only after the list: a blocked node uses no token.
    CHECK(f.counters().dropped[(size_t)Verdict::AdvertRate] == 3);
}

static void testSourceRate() {
    spam::Filter f;
    f.config().srcBurst = 2;
    f.config().srcPerMin = 6;  // one per 10 s
    CHECK(f.check(dm(1, 0xD0), 0, 0) == Verdict::Pass);
    CHECK(f.check(dm(1, 0xD0), 0, 0) == Verdict::Pass);
    CHECK(f.check(dm(1, 0xD0), 0, 0) == Verdict::SourceRate);
    CHECK(f.check(dm(1, 0xD0), 10000, 0) == Verdict::Pass);
    f.trustHash(0xD0);
    CHECK(f.check(dm(1, 0xD0), 10000, 0) == Verdict::Pass);
    // Floods without src_hash are keyed by first hop; zero-hop not limited.
    for (int i = 0; i < 2; i++) CHECK(f.check(chan(0x60, 2), 0, 0) == Verdict::Pass);
    CHECK(f.check(chan(0x60, 2), 0, 0) == Verdict::SourceRate);
    for (int i = 0; i < 5; i++) CHECK(f.check(chan(0x60, 0), 0, 0) == Verdict::Pass);
    // Many sources: the table recycles, never fails closed.
    for (int i = 0; i < 100; i++) CHECK(f.check(dm(1, (uint8_t)i), 0, 0) == Verdict::Pass);
}

static void testBlob() {
    spam::Filter f;
    f.config().mode = spam::Mode::Allow;
    f.config().chan = spam::ChanPolicy::FirstHop;
    f.config().advertRefillS = 1234;
    f.config().srcBurst = 9;
    uint8_t key[32];
    memset(key, 0x5A, 32);
    CHECK(f.add(key, 32, true, 0, 0));
    uint8_t ph[2] = {1, 2};
    CHECK(f.add(ph, 2, false, 3, 500));
    uint8_t buf[spam::Filter::kMaxBlob];
    size_t n = f.serialize(buf, sizeof(buf));
    CHECK(n == 12 + 5 + 32 + 5 + 2);
    CHECK(buf[0] == 'S' && buf[1] == 'F' && buf[2] == 1 && buf[3] == 2 && buf[11] == 2);
    CHECK(buf[12] == (0x80 | 32));
    CHECK(f.serialize(buf, n - 1) == 0);
    spam::Filter g;
    CHECK(g.deserialize(buf, n));
    CHECK(g.config().mode == spam::Mode::Allow && g.config().chan == spam::ChanPolicy::FirstHop);
    CHECK(g.config().advertRefillS == 1234 && g.config().srcBurst == 9);
    CHECK(g.count() == 2 && g.at(1).expires == 500 + 3 * 3600 && !g.at(1).allow);
    // Bad blobs leave the filter untouched.
    CHECK(!g.deserialize(buf, n - 1));
    buf[2] = 2;
    CHECK(!g.deserialize(buf, n));
    buf[2] = 1;
    buf[12] = 0x80 | 5;
    CHECK(!g.deserialize(buf, n));
    CHECK(g.count() == 2);
    CHECK(!g.deserialize(nullptr, 0));
}

int main() {
    testMalformed();
    testBlock();
    testShortEntryDoesNotShadowFullKey();
    testExpiry();
    testAllow();
    testAdvertRate();
    testSourceRate();
    testBlob();
    if (g_fail) { printf("%d failed\n", g_fail); return 1; }
    printf("spam_filter: all passed\n");
    return 0;
}
