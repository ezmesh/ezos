#include "../../../src/hardware/radio_monitor.h"
#include <cassert>
int main() {
    RadioMonitor m;
    m.packet(60500, 1000000, true);
    assert(m.minutes[0].tx_us == 500000 && m.minutes[1].tx_us == 500000);
    assert(m.tx_us_total == 1000000 && m.rx_us_total == 0);
    m.noise(61000, -110); m.noise(62000, -120);
    assert(m.minutes[1].samples == 2 && m.minutes[1].noise_sum == -230);
    RadioMonitor::NoiseAcc na = m.takeNoise();
    assert(na.n == 2 && na.min == -120 && na.max == -110 && na.sum == -230);
    assert(m.takeNoise().n == 0);
    // FLOOD ADVERT, two 2-byte hops, 100-byte payload.
    uint8_t p[1 + 1 + 4 + 100] = {0x11, 0x42, 1,2,3,4};
    m.classify(p, sizeof(p)); assert(m.types[4] == 1 && m.hops[2] == 1);
    p[1] = 0xc2; m.classify(p, sizeof(p)); assert(m.types[4] == 1 && m.invalid == 1);
    // An ADVERT too short to hold pubkey + timestamp + signature.
    p[1] = 0x42; m.classify(p, 50); assert(m.types[4] == 1 && m.invalid == 2);
    // Short noise-like frames with header 0x00-0x03 must not count as REQ.
    uint8_t z[8] = {0x00, 0, 0, 0, 0, 0, 0, 0};
    m.classify(z, sizeof(z)); assert(m.types[0] == 0 && m.invalid == 3);
    z[0] = 0x01; m.classify(z, sizeof(z)); assert(m.types[0] == 0 && m.invalid == 4);
    // A real-sized FLOOD REQ: dest + src + MAC + one AES block.
    uint8_t req[2 + 20] = {0x01, 0x00};
    m.classify(req, sizeof(req)); assert(m.types[0] == 1 && m.hops[0] == 1);
    // TRANSPORT_FLOOD REQ: 4 transport-code bytes before the path length.
    uint8_t treq[1 + 4 + 1 + 20] = {0x00, 9, 9, 9, 9, 0x00};
    m.classify(treq, sizeof(treq)); assert(m.types[0] == 2);
    // Truncated transport codes, oversized payload, payload version 1.
    m.classify(treq, 4); assert(m.invalid == 5);
    uint8_t big[2 + 185] = {0x09, 0x00};
    m.classify(big, sizeof(big)); assert(m.types[2] == 0 && m.invalid == 6);
    req[0] = 0x41; m.classify(req, sizeof(req)); assert(m.types[0] == 2 && m.invalid == 7);
    m.advance(3660000); assert(m.minutes[1].samples == 0);
    m.advance(0xfffffff0); m.advance(1000); assert(m.elapsed < 60000);
}
