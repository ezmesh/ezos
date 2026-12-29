#pragma once
#include <stdint.h>
#include <math.h>

// Seven samples span three minutes. A 15 mV fall exceeds ADC noise.
class ChargingTrend {
    float samples[7] = {};
    unsigned count = 0, next = 0;
    uint32_t last = 0;
    bool active = false;
public:
    bool charging() const { return active; }
    void update(uint32_t now, float volts) {
        if (count && uint32_t(now - last) < 30000) return;
        last = now;
        if (!isfinite(volts) || volts < 4.1f || volts > 4.5f) {
            count = next = 0; active = false; return;
        }
        if (count && volts < samples[(next + 6) % 7] - 0.015f) {
            count = next = 0; active = false;
        }
        samples[next] = volts;
        next = (next + 1) % 7;
        if (count < 7) ++count;
        active = count == 7 && volts >= samples[next] - 0.015f;
    }
};
