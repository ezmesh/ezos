#pragma once
#include <cstdint>
#include <cstddef>

// Fixed RAM history; monotonic deltas also work across millis() wrap.
struct RadioMinute {
    uint32_t tx_us = 0, rx_us = 0, samples = 0;
    float noise_sum = 0;
};
class RadioMonitor {
public:
    RadioMinute minutes[60]{};
    uint32_t types[16]{}, hops[64]{};
    unsigned current = 0;
    uint32_t elapsed = 0;
    // Totals since boot, for callers that take deltas over their own
    // interval (the home node's 5-minute stats, src/home/stats_proto.h).
    uint64_t tx_us_total = 0, rx_us_total = 0;
    uint32_t crc_errors = 0;  // frames dropped by readData with a CRC mismatch
    uint32_t rx_errors = 0;   // other readData failures
    uint32_t tx_dropped = 0;  // queued packets discarded because the chip refused the transmit
    uint32_t tx_timeouts = 0; // transmits whose TX_DONE interrupt never came
    uint32_t irq_lag_max_ms = 0;  // longest wait between DIO1 and reading the frame
    // Noise-floor samples since the last takeNoise().
    struct NoiseAcc {
        float min = 0, max = 0, sum = 0;
        uint32_t n = 0;
    } noise_acc;
    NoiseAcc takeNoise() {
        NoiseAcc a = noise_acc;
        noise_acc = NoiseAcc();
        return a;
    }
    void advance(uint32_t now) {
        uint32_t delta = now - last;
        last = now;
        uint64_t total = uint64_t(elapsed) + delta;
        uint32_t steps = total / 60000;
        elapsed = total % 60000;
        if (steps >= 60) { for (auto& m : minutes) m = {}; }
        else for (uint32_t i = 1; i <= steps; ++i) minutes[(current + i) % 60] = {};
        current = (current + steps) % 60;
    }
    void packet(uint32_t now, uint32_t us, bool tx) {
        advance(now);
        (tx ? tx_us_total : rx_us_total) += us;
        // Split estimated airtime backwards across minute boundaries.
        unsigned slot = current;
        uint32_t room = elapsed * 1000;
        for (unsigned i = 0; us && i < 60; ++i) {
            uint32_t part = us < room ? us : room;
            auto& m = minutes[slot];
            (tx ? m.tx_us : m.rx_us) += part;
            us -= part;
            slot = (slot + 59) % 60;
            room = 60000000;
        }
    }
    void noise(uint32_t now, float dbm) {
        advance(now);
        minutes[current].noise_sum += dbm;
        ++minutes[current].samples;
        if (noise_acc.n == 0 || dbm < noise_acc.min) noise_acc.min = dbm;
        if (noise_acc.n == 0 || dbm > noise_acc.max) noise_acc.max = dbm;
        noise_acc.sum += dbm;
        ++noise_acc.n;
    }
    // Tally a CRC-valid MeshCore frame by payload type and hop count.
    // Frames whose layout would fail MeshPacket::deserialize (truncated
    // transport codes or path, reserved hash size, oversized path or
    // payload), that carry a payload version other than 0, or whose
    // payload is shorter than the smallest valid packet of its type go
    // to `invalid` instead, so noise and foreign frames that pass the
    // radio's CRC don't show up as REQ (type 0, header byte 0x00-0x03).
    void classify(const uint8_t* data, size_t len) {
        if (!valid(data, len)) { ++invalid; return; }
        ++types[(data[0] >> 2) & 15];
        ++hops[data[pathPos(data)] & 63];
    }
    uint32_t invalid = 0;

    // Smallest payload a well-formed packet of type t can carry
    // (MeshCore wire format): encrypted types hold their 1-byte hashes,
    // the 2-byte MAC and at least one 16-byte AES block; ADVERT holds
    // pubkey + timestamp + signature; ACK a 4-byte CRC. 0 = no minimum.
    static size_t minPayload(unsigned t) {
        switch (t) {
            case 0: case 1: case 2: case 8: return 20;  // REQ RESPONSE TXT_MSG PATH
            case 3: return 4;                           // ACK
            case 4: return 100;                         // ADVERT
            case 5: case 6: return 19;                  // GRP_TXT GRP_DATA: channel hash
            case 7: return 51;                          // ANON_REQ: dest + pubkey
            default: return 0;
        }
    }


private:
    static size_t pathPos(const uint8_t* data) {
        return ((data[0] & 3) == 0 || (data[0] & 3) == 3) ? 5 : 1;
    }
    static bool valid(const uint8_t* data, size_t len) {
        if (len < 2 || (data[0] >> 6)) return false;
        size_t pos = pathPos(data);
        if (pos >= len) return false;
        unsigned width = (data[pos] >> 6) + 1, count = data[pos] & 63;
        if (width > 3 || width * count > 64) return false;
        size_t payload_at = pos + 1 + (size_t)width * count;
        if (payload_at > len) return false;
        size_t payload = len - payload_at;
        return payload <= 184 && payload >= minPayload((data[0] >> 2) & 15);
    }
    uint32_t last = 0;
};
