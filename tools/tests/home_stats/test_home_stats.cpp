// Host test for src/home/stats_proto.h and the kStats event encoding.
#include <cstdio>
#include <cstring>
#include <string>

#include "home/stats_proto.h"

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

int main() {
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
