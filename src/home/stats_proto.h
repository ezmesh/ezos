// Interval statistics for the home node (`log stats on`, lan_log.h).
// Pure logic, no Arduino headers, so tools/tests/home_stats/ runs it on
// the host.
//
// The firmware keeps its counters as totals since boot (MeshCore rx/tx/
// relay/dup/malformed, the LAN link, RadioMonitor airtime and CRC
// errors). StatsAgg remembers the totals at the start of an interval and
// turns the totals at its end into per-interval counts, so the counters
// themselves never need resetting. Unsigned subtraction keeps a delta
// right across a 32-bit wrap. Noise-floor samples arrive already
// aggregated (RadioMonitor::takeNoise: min / max / sum / count).
//
// RAM: one Counters snapshot (~110 bytes). Closed intervals go into the
// log push ring as kStats events, which share their slot with the
// heard-node fields, so they are recoverable with GET /events?since=
// like any other event while they are still in the ring.
#pragma once

#include <cstdint>

#include "lan_api_proto.h"

namespace homestats {

constexpr uint32_t kIntervalMs = 5u * 60u * 1000u;

// Totals since boot.
struct Counters {
    uint32_t rx = 0, tx = 0, relay = 0, lanRx = 0, lanTx = 0, dup = 0, lanSupp = 0;
    uint32_t malformed = 0, crc = 0;
    uint64_t rxAirUs = 0, txAirUs = 0;
    uint32_t types[16] = {};
};

// Noise-floor samples of one interval (dBm).
struct Noise {
    float min = 0, max = 0, sum = 0;
    uint32_t n = 0;
};

class StatsAgg {
public:
    bool started() const { return _started; }
    void start(uint32_t nowMs, const Counters& c) {
        _base = c;
        _at = nowMs;
        _started = true;
    }
    // True once a full interval has passed since start() or the last close().
    bool due(uint32_t nowMs) const { return _started && nowMs - _at >= kIntervalMs; }

    // Counts for the interval ending now; starts the next interval.
    lanapi::StatsObs close(uint32_t nowMs, const Counters& c, const Noise& n, uint32_t heap,
                           uint32_t heapMin, uint32_t upS) {
        lanapi::StatsObs o = {};
        o.durS = (nowMs - _at + 500) / 1000;
        o.upS = upS;
        o.rx = c.rx - _base.rx;
        o.tx = c.tx - _base.tx;
        o.relay = c.relay - _base.relay;
        o.lanRx = c.lanRx - _base.lanRx;
        o.lanTx = c.lanTx - _base.lanTx;
        o.dup = c.dup - _base.dup;
        o.lanSupp = c.lanSupp - _base.lanSupp;
        o.malformed = c.malformed - _base.malformed;
        o.crc = c.crc - _base.crc;
        o.rxAirMs = (uint32_t)((c.rxAirUs - _base.rxAirUs) / 1000);
        o.txAirMs = (uint32_t)((c.txAirUs - _base.txAirUs) / 1000);
        for (int i = 0; i < 16; i++) {
            uint32_t d = c.types[i] - _base.types[i];
            o.types[i] = d > 0xFFFF ? 0xFFFF : (uint16_t)d;
        }
        o.noiseN = n.n;
        if (n.n) {
            o.noiseMin = n.min;
            o.noiseMax = n.max;
            o.noiseAvg = n.sum / (float)n.n;
        }
        o.heap = heap;
        o.heapMin = heapMin;
        start(nowMs, c);
        return o;
    }

private:
    Counters _base;
    uint32_t _at = 0;
    bool _started = false;
};

}  // namespace homestats
