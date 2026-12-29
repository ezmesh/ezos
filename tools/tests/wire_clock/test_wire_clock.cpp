// Host test for src/mesh/wire_clock.h: on-air timestamps must rise
// strictly across calls and simulated reboots whatever the clock does.
#include "mesh/wire_clock.h"
#include <cstdio>

using namespace wireclock;

static int fails = 0;
#define CHECK(c) do { if (!(c)) { std::printf("FAIL line %d: %s\n", __LINE__, #c); fails++; } } while (0)

// Simulated device: NVS holds only the persisted mark.
struct Device {
    uint32_t nvs = 0, writes = 0, up = 0;
    State st;
    void boot() { st.restore(nvs); up = 0; }
    uint32_t send(Mode m, uint32_t wall) {
        uint32_t p = 0;
        uint32_t ts = st.next(m, wall, up, &p);
        if (p) { nvs = p; writes++; }
        return ts;
    }
};

int main() {
    const uint32_t T = 1766000000u;  // Dec 2025

    {   // Fresh device, clock unset: seeded counter, strictly rising.
        Device d; d.boot();
        uint32_t a = d.send(Mode::Clock, 0);
        CHECK(a == kCounterSeed);
        CHECK(d.send(Mode::Clock, 5) == a + 1);
    }
    {   // Valid clock is used; same second still gives unique values.
        Device d; d.boot();
        CHECK(d.send(Mode::Clock, T) == T);
        CHECK(d.send(Mode::Clock, T) == T + 1);
        CHECK(d.send(Mode::Clock, T) == T + 2);
        CHECK(d.send(Mode::Clock, T + 60) == T + 60);
    }
    {   // Invalid clocks (before 2024, after 2037) are ignored.
        Device d; d.boot();
        uint32_t a = d.send(Mode::Clock, 1600000000u);
        CHECK(a == kCounterSeed);
        CHECK(d.send(Mode::Clock, 0xF0000000u) == a + 1);
    }
    {   // Clock going backwards never lowers the value.
        Device d; d.boot();
        CHECK(d.send(Mode::Clock, T) == T);
        CHECK(d.send(Mode::Clock, T - 3600) == T + 1);
    }
    {   // Reboot with clock lost: beats everything sent before, then
        // advances with uptime from the persisted epoch.
        Device d; d.boot();
        uint32_t max = 0;
        for (uint32_t i = 0; i < 500; i++) max = d.send(Mode::Clock, T + i * 7);
        d.boot();
        uint32_t n = d.send(Mode::Clock, 0);
        CHECK(n > max);
        CHECK(n - max <= kBlock + 1);
        d.up = 3600;
        uint32_t m = d.send(Mode::Clock, 0);
        CHECK(m >= max + 3600);
        CHECK(d.send(Mode::Clock, T + 10) > m);  // clock back, behind mark
    }
    {   // Peer bootstrap: signed peer ADVERT time is used without a clock.
        Device d; d.boot();
        d.up = 100;
        d.st.observePeer(T, d.up);
        d.up = 160;
        CHECK(d.send(Mode::Clock, 0) == T + 60);
        // Implausible and far-future peer times are ignored.
        d.st.observePeer(12345, d.up);
        d.st.observePeer(T + 10 * 86400, d.up);
        CHECK(d.send(Mode::Clock, 0) == T + 61);
        // Without an estimate, a peer far past the build date is ignored.
        Device f; f.st.buildTs = T; f.boot();
        CHECK(f.st.buildTs == T);
        f.st.observePeer(T + 3u * 366u * 86400u, 0);
        CHECK(f.st.peerTs == 0);
        f.st.observePeer(T + 300u * 86400u, 0);
        CHECK(f.st.peerTs == T + 300u * 86400u);
        CHECK(buildEpochFromDate("Jan  1 2024") == 1704067200u);
        CHECK(buildEpochFromDate("Dec 25 2026") == 1798156800u);
        CHECK(buildEpochFromDate("Foo 25 2026") == 0);
        // Counter mode ignores peers.
        Device c; c.boot();
        c.st.observePeer(T, 0);
        CHECK(c.send(Mode::Counter, 0) == kCounterSeed);
    }
    {   // Counter mode ignores a valid clock and survives many reboots
        // with one write per boot plus one per block.
        Device d; d.boot();
        uint32_t prev = 0;
        for (int boot = 0; boot < 50; boot++) {
            d.boot();
            for (int i = 0; i < 37; i++) {
                d.up += 30;
                uint32_t ts = d.send(Mode::Counter, T);
                CHECK(ts > prev);
                CHECK(ts < T);
                prev = ts;
            }
        }
        CHECK(d.writes <= 50 + (50 * 37) / kBlock + 1);
    }
    {   // Switching modes keeps the sequence rising.
        Device d; d.boot();
        uint32_t a = d.send(Mode::Clock, T);
        uint32_t b = d.send(Mode::Counter, T + 100);
        CHECK(b == a + 1);
        CHECK(d.send(Mode::Clock, T + 50) == T + 50);
    }
    {   // Steady clock: writes about once per block of seconds.
        Device d; d.boot();
        for (uint32_t i = 0; i < 100; i++) d.send(Mode::Clock, T + i * 300);
        CHECK(d.writes <= (100 * 300) / kBlock + 1);
    }
    {   // Exhausted range refuses instead of wrapping.
        Device d; d.nvs = UINT32_MAX; d.boot();
        CHECK(d.send(Mode::Counter, 0) == 0);
        Device e; e.nvs = UINT32_MAX - 1; e.boot();
        CHECK(e.send(Mode::Counter, 0) == UINT32_MAX);
        CHECK(e.send(Mode::Counter, 0) == 0);
    }
    if (fails) { std::printf("%d failure(s)\n", fails); return 1; }
    std::printf("wire_clock: all tests passed\n");
    return 0;
}
