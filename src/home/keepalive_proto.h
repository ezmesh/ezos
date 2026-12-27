// Powerbank keep-alive settings of the home node (keepalive.h): parsing,
// formatting and the pulse schedule. Pure code, no Arduino, so the host
// test (tools/tests/home_keepalive) can cover it.
#pragma once

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>

namespace homeka {

enum class Mode : uint8_t { kOff = 0, kOn, kPulse };

struct Config {
    Mode mode = Mode::kOff;
    uint16_t periodS = 10;     // pulse mode: one burst every periodS
    uint16_t burstMs = 1500;   // pulse mode: burst length
};

constexpr uint16_t kDefaultPeriodS = 10;
constexpr uint16_t kDefaultBurstMs = 1500;
constexpr uint16_t kMinPeriodS = 2, kMaxPeriodS = 600;
// Capped below the 5 s task watchdog: the burst load task spins on core 0.
constexpr uint16_t kMinBurstMs = 100, kMaxBurstMs = 3000;

// Strict unsigned decimal, no sign, no trailing junk.
inline bool parseUint(const char* s, size_t len, uint32_t max, uint32_t& out) {
    if (len == 0 || len > 6) return false;
    uint32_t v = 0;
    for (size_t i = 0; i < len; i++) {
        if (s[i] < '0' || s[i] > '9') return false;
        v = v * 10 + (uint32_t)(s[i] - '0');
    }
    if (v > max) return false;
    out = v;
    return true;
}

// Parses the arguments of `power keepalive ...`: "off", "on",
// "<period_s>" or "<period_s> <burst_ms>" (space separated; the stored
// NVS form "<period_s>/<burst_ms>" is accepted too). False on anything
// else, including a burst that does not fit inside the period.
inline bool parse(const char* s, Config& out) {
    if (!s) return false;
    while (*s == ' ') s++;
    size_t n = strlen(s);
    while (n > 0 && (s[n - 1] == ' ' || s[n - 1] == '\r' || s[n - 1] == '\n')) n--;
    if (n == 3 && !strncmp(s, "off", 3)) { out = Config{}; return true; }
    if (n == 2 && !strncmp(s, "on", 2)) {
        out = Config{};
        out.mode = Mode::kOn;
        return true;
    }
    const char* sep = nullptr;
    for (size_t i = 0; i < n; i++) {
        if (s[i] == ' ' || s[i] == '/') { sep = s + i; break; }
    }
    size_t l1 = sep ? (size_t)(sep - s) : n;
    uint32_t period = 0, burst = kDefaultBurstMs;
    if (!parseUint(s, l1, kMaxPeriodS, period) || period < kMinPeriodS) return false;
    if (sep) {
        const char* b = sep;
        if (*b == '/') b++;
        while (*b == ' ') b++;
        size_t l2 = n - (size_t)(b - s);
        if (!parseUint(b, l2, kMaxBurstMs, burst)) return false;
    }
    if (burst < kMinBurstMs || burst >= period * 1000) return false;
    out.mode = Mode::kPulse;
    out.periodS = (uint16_t)period;
    out.burstMs = (uint16_t)burst;
    return true;
}

// "off", "on" or "pulse:10/1500" (the `ka=` status value).
inline void format(const Config& c, char* out, size_t len) {
    if (c.mode == Mode::kOff) snprintf(out, len, "off");
    else if (c.mode == Mode::kOn) snprintf(out, len, "on");
    else snprintf(out, len, "pulse:%u/%u", (unsigned)c.periodS, (unsigned)c.burstMs);
}

// NVS form: "off", "on" or "10/1500".
inline void formatStored(const Config& c, char* out, size_t len) {
    if (c.mode == Mode::kPulse) snprintf(out, len, "%u/%u", (unsigned)c.periodS, (unsigned)c.burstMs);
    else format(c, out, len);
}

// Pulse schedule driven from loop() with millis(): no blocking. tick()
// returns true while the burst should be active.
class Pulse {
public:
    void reset(uint32_t now) { _start = now; _started = true; }
    bool tick(const Config& c, uint32_t now) {
        if (c.mode != Mode::kPulse) return false;
        if (!_started) reset(now);
        uint32_t periodMs = (uint32_t)c.periodS * 1000;
        uint32_t into = (now - _start) % periodMs;
        return into < c.burstMs;
    }
private:
    uint32_t _start = 0;
    bool _started = false;
};

}  // namespace homeka
