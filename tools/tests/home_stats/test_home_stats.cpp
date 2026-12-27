// Host test for src/home/stats_proto.h and the kStats event encoding.
#include <cstdio>
#include <cstring>
#include <string>

#include "home/stats_proto.h"
#include "home/traffic_proto.h"

using namespace lanapi;
using namespace homestats;

static int failures = 0;
#define CHECK(c) do { if (!(c)) { fprintf(stderr, "%s:%d CHECK failed: %s\n", __FILE__, __LINE__, #c); failures++; } } while (0)

static bool has(const std::string& s, const char* part) { return s.find(part) != std::string::npos; }

static void testDeltas() {
    StatsAgg a;
    CHECK(!a.started() && !a.due(0));
    Counters c;
    c.rx = 0xFFFFFFF0u;  // wraps during the interval
    c.tx = 5;
    c.rxAirUs = 1000000;
    c.types[4] = 3;
    a.start(1000, c);
    CHECK(!a.due(1000 + kIntervalMs - 1));
    CHECK(a.due(1000 + kIntervalMs));
    Counters d = c;
    d.rx = 0x10;  // 0x20 packets later
    d.tx = 9;
    d.relay = 2;
    d.lanRx = 1; d.lanTx = 7; d.dup = 11; d.lanSupp = 1; d.malformed = 2; d.crc = 3;
    d.rxAirUs = 1000000 + 5250000;
    d.txAirUs = 1500000;
    d.types[4] = 13;
    d.types[5] = 70000;  // saturates at 16 bits
    Noise n;
    n.min = -121.5f; n.max = -104.0f; n.sum = -117.0f * 300; n.n = 300;
    StatsObs o = a.close(1000 + kIntervalMs, d, n, 120000, 90000, 301);
    CHECK(o.durS == 300 && o.upS == 301);
    CHECK(o.rx == 0x20 && o.tx == 4 && o.relay == 2);
    CHECK(o.lanRx == 1 && o.lanTx == 7 && o.dup == 11 && o.lanSupp == 1 && o.malformed == 2 && o.crc == 3);
    CHECK(o.rxAirMs == 5250 && o.txAirMs == 1500);
    CHECK(o.types[4] == 10 && o.types[5] == 0xFFFF && o.types[0] == 0);
    CHECK(o.noiseN == 300 && o.noiseMin == -121.5f && o.noiseMax == -104.0f);
    CHECK(o.noiseAvg > -117.01f && o.noiseAvg < -116.99f);
    CHECK(o.heap == 120000 && o.heapMin == 90000);
    // The next interval starts at the close, from the new totals.
    CHECK(!a.due(1000 + kIntervalMs + 1000));
    StatsObs z = a.close(1000 + 2 * kIntervalMs, d, Noise(), 1, 1, 601);
    CHECK(z.rx == 0 && z.tx == 0 && z.txAirMs == 0 && z.noiseN == 0 && z.types[4] == 0);
    // millis() wrap between start and close.
    StatsAgg w;
    w.start(0xFFFFFF00u, Counters());
    CHECK(w.due(0xFFFFFF00u + kIntervalMs));
    CHECK(w.close(0xFFFFFF00u + kIntervalMs, Counters(), Noise(), 0, 0, 0).durS == 300);
}

static void testEncode() {
    Event e;
    e.type = EventType::kStats;
    StatsObs o = {};
    o.durS = 300; o.upS = 86400; o.rx = 40; o.tx = 12; o.relay = 9; o.lanRx = 3; o.lanTx = 5;
    o.dup = 17; o.lanSupp = 1; o.crc = 2; o.rxAirMs = 5200; o.txAirMs = 1400;
    o.types[4] = 6; o.types[15] = 1; o.heap = 120000; o.heapMin = 90000;
    e.stats = o;
    e.ts = 1700000300;
    std::string out;
    encodeEvent(e, "home-a", out, 7);
    CHECK(has(out, "{\"type\":\"stats\",\"dur\":300,\"up\":86400,\"rx\":40,\"tx\":12,\"relay\":9,\"lan_rx\":3,\"lan_tx\":5,"));
    CHECK(has(out, "\"dup\":17,\"lan_supp\":1,\"malformed\":0,\"crc\":2,\"rx_air_ms\":5200,\"tx_air_ms\":1400,"));
    CHECK(has(out, "\"duty\":0.467,"));
    CHECK(has(out, "\"types\":[0,0,0,0,6,0,0,0,0,0,0,0,0,0,0,1]"));
    CHECK(has(out, "\"heap\":120000,\"heap_min\":90000"));
    CHECK(!has(out, "noise"));  // no samples: left out
    CHECK(has(out, "\"ts\":1700000300,"));
    CHECK(has(out, "\"node\":\"home-a\",\"seq\":0,\"boot\":7}"));
    e.stats.noiseN = 290; e.stats.noiseMin = -121.5f; e.stats.noiseAvg = -117.25f; e.stats.noiseMax = -104.0f;
    out.clear();
    encodeEvent(e, "home-a", out, 0);
    CHECK(has(out, ",\"noise_n\":290,\"noise_min\":-121.5,\"noise_avg\":-117.2,\"noise_max\":-104.0,"));
    // Not-a-number noise is never sent.
    e.stats.noiseAvg = 0.0f / 0.0f;
    out.clear();
    encodeEvent(e, "home-a", out, 0);
    CHECK(!has(out, "noise"));
    // Zero-length interval: no division by zero.
    e.stats.durS = 0;
    out.clear();
    encodeEvent(e, "x", out, 0);
    CHECK(has(out, "\"duty\":0.000,"));
}

static void testRing() {
    // A stats event takes one ring slot like a message and comes back
    // through the catch-up encoder.
    EventRing<4> r;
    Event m;
    m.type = EventType::kChannel;
    strcpy(m.channel, "#t");
    strcpy(m.text, "hi");
    r.push(m);
    Event s;
    s.type = EventType::kStats;
    s.stats = StatsObs();
    s.stats.durS = 300;
    s.stats.rx = 4;
    r.push(s);
    r.markSent(2);
    std::string out;
    CHECK(encodeSince(r, "home-a", 3, 1, 8, 4096, out) == 1);
    CHECK(has(out, "\"type\":\"stats\"") && has(out, "\"rx\":4,") && has(out, "\"seq\":2,\"boot\":3}"));
    CHECK(sizeof(Event) < 512);
}

static int countOf(const hometraffic::Table<64>& t, uint8_t kind, uint8_t type, uint8_t key) {
    for (size_t i = 0; i < t.size(); i++)
        if (t.at(i).kind == (uint8_t)(kind << 4 | type) && t.at(i).key == key) return t.at(i).n;
    return 0;
}

static void testTraffic() {
    using namespace hometraffic;
    Table<64> t;
    uint8_t dm[20] = {0x11, 0xA3};  // dest 0x11, src 0xA3
    uint8_t path[3] = {0x05, 0x06, 0x07};
    Pkt p;
    p.type = kTxtMsg; p.route = kRouteFlood; p.hops = 3; p.path = path; p.payload = dm; p.payloadLen = sizeof(dm);
    t.note(p);
    t.note(p);
    CHECK(countOf(t, kSrc, kTxtMsg, 0xA3) == 2);
    CHECK(countOf(t, kEntry, kTxtMsg, 0x05) == 2);
    CHECK(countOf(t, kLast, 0, 0x07) == 2);
    CHECK(countOf(t, kRelay, 0, 0x06) == 2);
    CHECK(countOf(t, kZero, kTxtMsg, 0xA3) == 0);
    // Two-byte hashes: first byte of each hop.
    uint8_t path2[4] = {0x21, 0xFF, 0x22, 0xEE};
    uint8_t grp[10] = {0x3C};
    Pkt g;
    g.type = kGrpTxt; g.route = kRouteTransportFlood; g.hops = 2; g.hashSize = 2; g.path = path2;
    g.payload = grp; g.payloadLen = sizeof(grp);
    t.note(g);
    CHECK(countOf(t, kChan, kGrpTxt, 0x3C) == 1);
    CHECK(countOf(t, kEntry, kGrpTxt, 0x21) == 1);
    CHECK(countOf(t, kLast, 0, 0x22) == 1);
    CHECK(countOf(t, kRelay, 0, 0xFF) == 0);
    // 0-hop ADVERT: origin and direct sender.
    uint8_t adv[110] = {0x9D};
    Pkt a;
    a.type = kAdvert; a.route = kRouteFlood; a.payload = adv; a.payloadLen = sizeof(adv);
    t.note(a);
    CHECK(countOf(t, kAdv, kAdvert, 0x9D) == 1);
    CHECK(countOf(t, kZero, kAdvert, 0x9D) == 1);
    // Direct route: no path attribution.
    size_t before = t.size();
    Pkt d = p;
    d.route = 2;
    t.note(d);
    CHECK(t.size() == before && countOf(t, kSrc, kTxtMsg, 0xA3) == 3);
    // Overflow.
    Table<2> small;
    Pkt r = p;
    r.route = 2;
    for (int i = 0; i < 3; i++) { dm[1] = (uint8_t)i; small.note(r); }
    CHECK(small.size() == 2 && small.overflow() == 1);

    // Event encoding.
    Event e;
    e.type = EventType::kTraffic;
    e.traffic.durS = 300; e.traffic.upS = 900; e.traffic.part = 1; e.traffic.parts = 2;
    e.traffic.overflow = 0; e.traffic.n = 2;
    e.traffic.kind[0] = 0x22; e.traffic.key[0] = 0x3C; e.traffic.count[0] = 4;
    e.traffic.kind[1] = 0x40; e.traffic.key[1] = 0x05; e.traffic.count[1] = 9;
    snprintf(e.text, sizeof(e.text), "3c=#ops,zz,4=x,");
    e.ts = 1700000300;
    std::string out;
    encodeEvent(e, "home-a", out, 7);
    CHECK(has(out, "\"type\":\"traffic\",\"dur\":300,\"up\":900,\"part\":1,\"parts\":2"));
    CHECK(has(out, "\"rows\":[[34,60,4],[64,5,9]]"));
    CHECK(has(out, "\"chans\":{\"3c\":\"#ops\"}"));
    CHECK(has(out, "\"seq\":"));
}

static void testAnon() {
    using namespace hometraffic;
    AnonTable<2> t;
    uint8_t pl[40] = {0x5E};
    for (int i = 0; i < 32; i++) pl[1 + i] = (uint8_t)(0xA0 + i);
    Pkt p;
    p.type = kAnonReq; p.route = kRouteFlood; p.payload = pl; p.payloadLen = sizeof(pl);
    t.note(p);
    t.note(p);
    CHECK(t.size() == 1 && t.at(0).n == 2 && t.at(0).dest == 0x5E && t.at(0).pub[7] == 0xA7);
    pl[0] = 0x11;
    t.note(p);
    pl[0] = 0x12;
    t.note(p);
    CHECK(t.size() == 2 && t.overflow() == 1);
    Pkt s = p;
    s.payloadLen = 20;  // too short for a pubkey
    t.clear();
    t.note(s);
    CHECK(t.size() == 0);
    Event e;
    e.type = EventType::kAnon;
    e.anon.durS = 300; e.anon.upS = 600; e.anon.part = 0; e.anon.parts = 1; e.anon.overflow = 0; e.anon.n = 1;
    for (int i = 0; i < 8; i++) e.anon.pub[0][i] = (uint8_t)(0xA0 + i);
    e.anon.dest[0] = 0x5E; e.anon.count[0] = 12;
    std::string out;
    encodeEvent(e, "home-a", out, 7);
    CHECK(has(out, "\"type\":\"anon\",\"dur\":300,\"up\":600"));
    CHECK(has(out, "\"rows\":[[\"a0a1a2a3a4a5a6a7\",\"5e\",12]]"));
}

int main() {
    testTraffic();
    testAnon();
    testDeltas();
    testEncode();
    testRing();
    if (failures) {
        fprintf(stderr, "home_stats: %d failure(s)\n", failures);
        return 1;
    }
    printf("home_stats tests passed\n");
    return 0;
}
