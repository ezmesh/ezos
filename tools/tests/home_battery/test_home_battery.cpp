#include <cassert>
#include <cstdio>
#include <string>

#include "home/battery_proto.h"
#include "home/lan_api_proto.h"

using namespace homebatt;

static void testCurve() {
    assert(percentFromMv(0) == 0);
    assert(percentFromMv(3300) == 0);
    assert(percentFromMv(4200) == 100);
    assert(percentFromMv(4400) == 100);
    assert(percentFromMv(3840) == 50);
    assert(percentFromMv(3730) == 20);
    assert(percentFromMv(4020) == 80);
    // Between points: 3925 lies between 3910 (65) and 3950 (70).
    int p = percentFromMv(3930);
    assert(p >= 67 && p <= 68);
    // Monotonic over the whole range.
    int last = -1;
    for (uint32_t mv = 3000; mv <= 4300; mv++) {
        int q = percentFromMv(mv);
        assert(q >= last);
        last = q;
    }
}

static void testPlausible() {
    assert(!plausible(0));
    assert(!plausible(2799));
    assert(plausible(2800));
    assert(plausible(4200));
    assert(!plausible(4501));
}

static void testCtrl() {
    Ctrl c = Ctrl::kAuto;
    assert(parseCtrl("high", c) && c == Ctrl::kHigh);
    assert(parseCtrl("low", c) && c == Ctrl::kLow);
    assert(parseCtrl("auto", c) && c == Ctrl::kAuto);
    assert(!parseCtrl("HIGH", c));
    assert(!parseCtrl("", c));
    assert(!strcmp(ctrlName(Ctrl::kLow), "low"));
}

static void testTrend() {
    Trend t;
    assert(t.state(3900) == Charge::kUnknown);
    float s = 0;
    // Discharging at 20 mV/h, one sample a minute for 30 minutes.
    Trend d;
    for (uint32_t i = 0; i <= 30; i++) d.add(1000 + i * 60, 3900 - i / 3);
    assert(d.slope(s) && s < -15 && s > -25);
    assert(d.state(3890) == Charge::kDischarging);
    // Charging: +300 mV/h.
    Trend c;
    for (uint32_t i = 0; i <= 20; i++) c.add(i * 60, 3800 + i * 5);
    assert(c.state(3900) == Charge::kCharging);
    // Held at 4.2 V by the charger: full.
    Trend f;
    for (uint32_t i = 0; i <= 20; i++) f.add(i * 60, 4190 + (i % 2) * 5);
    assert(f.state(4190) == Charge::kFull);
    // Too short a span: unknown, however steep.
    Trend shortSpan;
    for (uint32_t i = 0; i < 16; i++) shortSpan.add(i * 30, 3900 - i * 10);
    assert(shortSpan.state(3750) == Charge::kUnknown);
    // ADC noise of one or two steps on a flat cell, with one low outlier
    // at the start (as seen on hardware): not charging, not discharging.
    Trend noisy;
    static const int kNoise[] = {-55, 0, 5, 0, -5, 0, 5, 5, 0, -5, 0, 0, 5, -5, 0, 5, 0, -5, 0, 5, 0};
    for (uint32_t i = 0; i < 21; i++) noisy.add(i * 60, (uint32_t)(3900 + kNoise[i]));
    assert(noisy.state(3900) == Charge::kUnknown);
    // Flat mid-range: unknown.
    Trend flat;
    for (uint32_t i = 0; i <= 30; i++) flat.add(i * 60, 3900);
    assert(flat.state(3900) == Charge::kUnknown);
    // Ring keeps working past kN samples, and across an uptime wrap.
    Trend w;
    for (uint32_t i = 0; i < 60; i++) w.add(0xFFFFF000u + i * 60, 4000 - i);
    assert(w.count() == Trend::kN);
    assert(w.slope(s) && s < -55 && s > -65);
}

static void testStatus() {
    char buf[64];
    formatStatus(buf, sizeof(buf), true, 3987, 76, Charge::kDischarging);
    assert(!strcmp(buf, "batt=3987mV bpct=76 bchg=discharging"));
    uint32_t mv = 0;
    int pct = 0;
    Charge c = Charge::kUnknown;
    std::string line = std::string("name=x rx=1 ") + buf;
    assert(parseStatus(line.c_str(), mv, pct, c));
    assert(mv == 3987 && pct == 76 && c == Charge::kDischarging);
    formatStatus(buf, sizeof(buf), false, 0, 0, Charge::kUnknown);
    assert(!strcmp(buf, "batt=none"));
    assert(!parseStatus(buf, mv, pct, c));
    assert(!parseStatus("rx=1", mv, pct, c));
}

static void testStatsJson() {
    lanapi::Event e;
    e.type = lanapi::EventType::kStats;
    e.stats = {};
    e.stats.durS = 300;
    std::string out;
    lanapi::encodeEvent(e, "home", out);
    assert(out.find("batt_mv") == std::string::npos);
    e.stats.battMv = 4012;
    e.stats.battPct = 79;
    e.stats.battChg = (uint8_t)Charge::kCharging;
    out.clear();
    lanapi::encodeEvent(e, "home", out);
    assert(out.find("\"batt_mv\":4012,\"batt_pct\":79,\"batt_chg\":\"charging\"") != std::string::npos);
}

int main() {
    testCurve();
    testPlausible();
    testCtrl();
    testTrend();
    testStatus();
    testStatsJson();
    puts("home battery tests passed");
}
