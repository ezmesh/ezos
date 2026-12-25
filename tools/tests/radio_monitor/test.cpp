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
    uint8_t p[] = {0x11, 0x42, 1,2,3,4,5};
    m.classify(p, sizeof(p)); assert(m.types[4] == 1 && m.hops[2] == 1);
    p[1] = 0xc2; m.classify(p, sizeof(p)); assert(m.types[4] == 1);
    m.advance(3660000); assert(m.minutes[1].samples == 0);
    m.advance(0xfffffff0); m.advance(1000); assert(m.elapsed < 60000);
}
