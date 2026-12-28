// Planned WiFi-off policy of the home node (`power wifi ...`, power.h):
// parsing, formatting and the on/off decision. Pure code, no Arduino, so
// the host test (tools/tests/home_wifipol) can cover it.
//
//   on             WiFi stays on (default)
//   off            WiFi off until `power wifi on`
//   auto <pct>     off while the battery is below pct, on again at
//                  pct + 5 (hysteresis); on without a battery reading
//   night <HH-HH>  off between the two local hours (the window may wrap
//                  midnight, e.g. 23-06); on while the clock is not set
#pragma once

#include <cstdint>
#include <cstdio>
#include <cstring>

namespace homewifi {

enum class Mode : uint8_t { kOn = 0, kOff, kAuto, kNight };

struct Policy {
    Mode mode = Mode::kOn;
    uint8_t pct = 0;        // kAuto: threshold, 5..90
    uint8_t fromH = 0;      // kNight: off from this local hour ...
    uint8_t toH = 0;        // ... until this one (exclusive), 0..23, != fromH
};

constexpr uint8_t kMinPct = 5, kMaxPct = 90;
constexpr uint8_t kHysteresisPct = 5;

inline bool parseUint(const char* s, size_t len, uint32_t max, uint32_t& out) {
    if (len == 0 || len > 3) return false;
    uint32_t v = 0;
    for (size_t i = 0; i < len; i++) {
        if (s[i] < '0' || s[i] > '9') return false;
        v = v * 10 + (uint32_t)(s[i] - '0');
    }
    if (v > max) return false;
    out = v;
    return true;
}

// Parses the arguments of `power wifi ...`: "on", "off", "auto <pct>",
// "night <HH-HH>". The stored NVS forms "auto:<pct>" and "night:<HH-HH>"
// are accepted too. False on anything else.
inline bool parse(const char* s, Policy& out) {
    if (!s) return false;
    while (*s == ' ') s++;
    size_t n = strlen(s);
    while (n > 0 && (s[n - 1] == ' ' || s[n - 1] == '\r' || s[n - 1] == '\n')) n--;
    Policy p;
    if (n == 2 && !strncmp(s, "on", 2)) { out = p; return true; }
    if (n == 3 && !strncmp(s, "off", 3)) { p.mode = Mode::kOff; out = p; return true; }
    const bool isAuto = n > 5 && !strncmp(s, "auto", 4) && (s[4] == ' ' || s[4] == ':');
    const bool isNight = n > 6 && !strncmp(s, "night", 5) && (s[5] == ' ' || s[5] == ':');
    if (!isAuto && !isNight) return false;
    const char* a = s + (isAuto ? 5 : 6);
    const char* end = s + n;
    while (a < end && *a == ' ') a++;
    if (isAuto) {
        size_t len = (size_t)(end - a);
        if (len > 0 && a[len - 1] == '%') len--;
        uint32_t pct = 0;
        if (!parseUint(a, len, kMaxPct, pct) || pct < kMinPct) return false;
        p.mode = Mode::kAuto;
        p.pct = (uint8_t)pct;
    } else {
        const char* dash = nullptr;
        for (const char* c = a; c < end; c++) {
            if (*c == '-') { dash = c; break; }
        }
        uint32_t from = 0, to = 0;
        if (!dash || !parseUint(a, (size_t)(dash - a), 23, from)
            || !parseUint(dash + 1, (size_t)(end - dash - 1), 23, to) || from == to) return false;
        p.mode = Mode::kNight;
        p.fromH = (uint8_t)from;
        p.toH = (uint8_t)to;
    }
    out = p;
    return true;
}

// "on", "off", "auto:30" or "night:01-07": the NVS form and the text in
// status replies.
inline void format(const Policy& p, char* out, size_t len) {
    switch (p.mode) {
        case Mode::kOff: snprintf(out, len, "off"); break;
        case Mode::kAuto: snprintf(out, len, "auto:%u", (unsigned)p.pct); break;
        case Mode::kNight: snprintf(out, len, "night:%02u-%02u", (unsigned)p.fromH, (unsigned)p.toH); break;
        default: snprintf(out, len, "on"); break;
    }
}

// Short reason for status and hub events: "manual", "auto" or "night".
inline const char* reasonName(Mode m) {
    return m == Mode::kOff ? "manual" : m == Mode::kAuto ? "auto" : m == Mode::kNight ? "night" : "on";
}

// What decide() knows about the node.
struct Inputs {
    bool battValid = false;   // a plausible battery reading exists
    int battPct = 0;
    bool timeValid = false;   // wall clock set (NTP)
    int localHour = 0;        // 0..23
    int localMinute = 0;      // 0..59
};

inline bool inWindow(const Policy& p, int hour) {
    if (p.fromH < p.toH) return hour >= p.fromH && hour < p.toH;
    return hour >= p.fromH || hour < p.toH;   // wraps midnight
}

// True when WiFi should be off now. `off` is the current state, which
// gives the battery threshold its hysteresis. Missing inputs fail to
// "on": a node that cannot tell must stay reachable.
inline bool decide(const Policy& p, const Inputs& in, bool off) {
    switch (p.mode) {
        case Mode::kOff:
            return true;
        case Mode::kAuto:
            if (!in.battValid) return false;
            return off ? in.battPct < p.pct + kHysteresisPct : in.battPct < p.pct;
        case Mode::kNight:
            return in.timeValid && inWindow(p, in.localHour);
        default:
            return false;
    }
}

// Longest time the current off period can still last, in seconds, for the
// hub: the rest of the night window. 0 = open-ended (manual and battery
// policies have no end time).
inline uint32_t expectedOffSeconds(const Policy& p, const Inputs& in) {
    if (p.mode != Mode::kNight || !in.timeValid || !inWindow(p, in.localHour)) return 0;
    int hours = (p.toH - in.localHour + 24) % 24;
    if (hours == 0) hours = 24;
    return (uint32_t)(hours * 3600 - in.localMinute * 60);
}

}  // namespace homewifi
