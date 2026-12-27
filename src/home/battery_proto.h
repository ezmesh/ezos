// Battery logic of the home node (Heltec V3 LiPo), kept free of Arduino
// headers so tools/tests/home_battery/ runs it on the host. The ADC side
// lives in battery.cpp.
//
// Percent comes from a single-cell LiPo resting-voltage curve, not a
// straight line: the cell spends most of its capacity between 3.7 and
// 4.0 V. The charge state is guessed from the voltage trend, because the
// V3 has no VBUS or charger-status pin wired to the ESP32.
#pragma once

#include <cstdint>
#include <cstdio>
#include <cstring>

namespace homebatt {

// A reading outside this range means the divider is off (wrong ADC_CTRL
// polarity: the pin reads ~0 V) or no cell is connected.
constexpr uint16_t kMinPlausibleMv = 2800;
constexpr uint16_t kMaxPlausibleMv = 4500;

inline bool plausible(uint32_t mv) { return mv >= kMinPlausibleMv && mv <= kMaxPlausibleMv; }

// Resting voltage (mV) -> state of charge (%), typical 1S LiPo curve.
// Linear between points, clamped at both ends.
inline int percentFromMv(uint32_t mv) {
    static const uint16_t kCurve[][2] = {
        {3300, 0},  {3500, 3},  {3600, 5},  {3690, 10}, {3710, 15}, {3730, 20}, {3750, 25},
        {3770, 30}, {3790, 35}, {3800, 40}, {3820, 45}, {3840, 50}, {3850, 55}, {3870, 60},
        {3910, 65}, {3950, 70}, {3980, 75}, {4020, 80}, {4080, 85}, {4110, 90}, {4150, 95},
        {4200, 100},
    };
    constexpr size_t n = sizeof(kCurve) / sizeof(kCurve[0]);
    if (mv <= kCurve[0][0]) return 0;
    if (mv >= kCurve[n - 1][0]) return 100;
    for (size_t i = 1; i < n; i++) {
        if (mv <= kCurve[i][0]) {
            uint32_t v0 = kCurve[i - 1][0], v1 = kCurve[i][0];
            uint32_t p0 = kCurve[i - 1][1], p1 = kCurve[i][1];
            return (int)(p0 + ((mv - v0) * (p1 - p0) + (v1 - v0) / 2) / (v1 - v0));
        }
    }
    return 100;
}

// ADC_CTRL (GPIO37) level that switches the divider on. V3.0 boards
// enable it with LOW, V3.1/V3.2 with HIGH.
enum class Ctrl : uint8_t { kAuto = 0, kHigh = 1, kLow = 2 };

inline const char* ctrlName(Ctrl c) {
    return c == Ctrl::kHigh ? "high" : c == Ctrl::kLow ? "low" : "auto";
}

inline bool parseCtrl(const char* s, Ctrl& out) {
    if (!strcmp(s, "high")) out = Ctrl::kHigh;
    else if (!strcmp(s, "low")) out = Ctrl::kLow;
    else if (!strcmp(s, "auto")) out = Ctrl::kAuto;
    else return false;
    return true;
}

enum class Charge : uint8_t { kUnknown = 0, kCharging, kDischarging, kFull };

inline const char* chargeName(Charge c) {
    switch (c) {
        case Charge::kCharging: return "charging";
        case Charge::kDischarging: return "discharging";
        case Charge::kFull: return "full";
        default: return "unknown";
    }
}

// Voltage trend over the last readings (one per minute). The slope is a
// least-squares fit in mV per hour over up to kN samples; at least
// kMinSamples spanning kMinSpanS are needed before a state is reported.
// One ADC step is ~5 mV at the battery (x4.9 divider), and readings wander
// by a step or two, so a short window turns that noise into slopes of
// tens of mV/h. Over 20-30 minutes the noise drops below ~10 mV/h, while
// a charger lifts the cell by 100+ mV/h until it nears 4.2 V and a
// repeater drains roughly 10-30 mV/h.
class Trend {
public:
    static constexpr size_t kN = 30;
    static constexpr size_t kMinSamples = 15;
    static constexpr uint32_t kMinSpanS = 20 * 60;

    void add(uint32_t tS, uint32_t mv) {
        _t[_next] = tS;
        _mv[_next] = mv;
        _next = (_next + 1) % kN;
        if (_count < kN) _count++;
    }
    void clear() { _count = _next = 0; }
    size_t count() const { return _count; }

    // Slope in mV/h; false when there is too little data.
    bool slope(float& mvPerH) const {
        if (_count < kMinSamples) return false;
        size_t first = (_next + kN - _count) % kN;
        uint32_t t0 = _t[first];
        uint32_t tLast = _t[(_next + kN - 1) % kN];
        if (tLast - t0 < kMinSpanS) return false;
        double sx = 0, sy = 0, sxx = 0, sxy = 0;
        for (size_t i = 0; i < _count; i++) {
            size_t k = (first + i) % kN;
            double x = (double)(_t[k] - t0) / 3600.0, y = (double)_mv[k];
            sx += x; sy += y; sxx += x * x; sxy += x * y;
        }
        double d = _count * sxx - sx * sx;
        if (d <= 0) return false;
        mvPerH = (float)((_count * sxy - sx * sy) / d);
        return true;
    }

    Charge state(uint32_t mv) const {
        float s;
        if (!slope(s)) return Charge::kUnknown;
        if (mv >= 4150 && s > -5.0f) return Charge::kFull;   // held up by the charger
        if (s >= 60.0f) return Charge::kCharging;
        if (s <= -8.0f) return Charge::kDischarging;
        return Charge::kUnknown;
    }

private:
    uint32_t _t[kN] = {};
    uint32_t _mv[kN] = {};
    size_t _count = 0, _next = 0;
};

// Counts "external power lost" events: the charge state falls from
// charging or full to discharging. kUnknown readings in between (the trend
// needs a few minutes to settle) neither count nor clear the powered
// state, so one cut is counted once.
class PowerLoss {
public:
    // Feed every new charge state; returns true on a loss.
    bool update(Charge c) {
        if (c == Charge::kCharging || c == Charge::kFull) {
            _powered = true;
        } else if (c == Charge::kDischarging && _powered) {
            _powered = false;
            _count++;
            return true;
        }
        return false;
    }
    uint32_t count() const { return _count; }
private:
    bool _powered = false;
    uint32_t _count = 0;
};

// Status fragment: "batt=3987mV bpct=76 bchg=discharging", or
// "batt=none" without a plausible reading. Shared by `status`, `batt`
// and the admin status text, and parsed by the hub and the T-Deck.
inline void formatStatus(char* out, size_t len, bool ok, uint32_t mv, int pct, Charge c) {
    if (!ok) {
        snprintf(out, len, "batt=none");
        return;
    }
    snprintf(out, len, "batt=%lumV bpct=%d bchg=%s", (unsigned long)mv, pct, chargeName(c));
}

// Parses formatStatus() output back (host tests and tools); false for
// "batt=none" or anything malformed.
inline bool parseStatus(const char* s, uint32_t& mv, int& pct, Charge& c) {
    const char* p = strstr(s, "batt=");
    if (!p) return false;
    unsigned long v = 0;
    int q = 0;
    char chg[16] = {};
    if (sscanf(p, "batt=%lumV bpct=%d bchg=%15s", &v, &q, chg) != 3) return false;
    mv = (uint32_t)v;
    pct = q;
    if (!strcmp(chg, "charging")) c = Charge::kCharging;
    else if (!strcmp(chg, "discharging")) c = Charge::kDischarging;
    else if (!strcmp(chg, "full")) c = Charge::kFull;
    else c = Charge::kUnknown;
    return true;
}

}  // namespace homebatt
