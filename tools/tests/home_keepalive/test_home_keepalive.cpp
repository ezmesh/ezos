#include <cassert>
#include <cstdio>
#include <cstring>
#include <string>

#include "home/battery_proto.h"
#include "home/keepalive_proto.h"

using namespace homeka;

static std::string fmt(const Config& c) {
    char b[32];
    format(c, b, sizeof b);
    return b;
}

static void testParse() {
    Config c;
    assert(parse("off", c) && c.mode == Mode::kOff);
    assert(parse(" on ", c) && c.mode == Mode::kOn);
    assert(parse("10", c) && c.mode == Mode::kPulse && c.periodS == 10 && c.burstMs == 1500);
    assert(parse("10 1500", c) && c.periodS == 10 && c.burstMs == 1500);
    assert(parse("30  500", c) && c.periodS == 30 && c.burstMs == 500);
    assert(parse("10/1500", c) && c.periodS == 10 && c.burstMs == 1500);  // stored form
    assert(parse("2 100", c));
    assert(parse("600 3000", c));
    const char* bad[] = {"", "maybe", "ON", "1", "601", "0", "-5", "10 99", "10 3001", "2 2000",
                         "10 1500 7", "10x", "10 ", "  ", "10 abc", "1234567", "10//1500", nullptr};
    for (int i = 0; bad[i]; i++) {
        Config d;
        d.mode = Mode::kOn;
        bool ok = parse(bad[i], d);
        // "10 " trims to "10", a valid pulse config.
        if (!strcmp(bad[i], "10 ")) { assert(ok && d.mode == Mode::kPulse); continue; }
        if (ok) { fprintf(stderr, "accepted bad input '%s'\n", bad[i]); assert(false); }
        assert(d.mode == Mode::kOn);  // untouched on failure
    }
    assert(!parse(nullptr, c));
}

static void testFormat() {
    Config c;
    assert(fmt(c) == "off");
    c.mode = Mode::kOn;
    assert(fmt(c) == "on");
    assert(parse("10 1500", c) && fmt(c) == "pulse:10/1500");
    char s[24];
    formatStored(c, s, sizeof s);
    assert(!strcmp(s, "10/1500"));
    Config back;
    assert(parse(s, back) && back.periodS == 10 && back.burstMs == 1500);
}

static void testPulse() {
    Config c;
    assert(parse("10 1500", c));
    Pulse p;
    p.reset(1000);
    assert(p.tick(c, 1000));
    assert(p.tick(c, 2499));
    assert(!p.tick(c, 2500));
    assert(!p.tick(c, 10999));
    assert(p.tick(c, 11000));
    // Wraps across the millis() rollover without a burst stuck on.
    p.reset(0xFFFFF000u);
    int on = 0;
    for (uint32_t t = 0; t < 20000; t += 10) on += p.tick(c, 0xFFFFF000u + t);
    assert(on >= 290 && on <= 310);
    Config off;
    assert(!p.tick(off, 5));
}

static void testPowerLoss() {
    using homebatt::Charge;
    homebatt::PowerLoss l;
    assert(!l.update(Charge::kDischarging));   // never powered: not a loss
    assert(!l.update(Charge::kCharging));
    assert(!l.update(Charge::kUnknown));
    assert(l.update(Charge::kDischarging) && l.count() == 1);
    assert(!l.update(Charge::kDischarging) && l.count() == 1);
    assert(!l.update(Charge::kFull));
    assert(l.update(Charge::kDischarging) && l.count() == 2);
}

int main() {
    testParse();
    testFormat();
    testPulse();
    testPowerLoss();
    printf("home_keepalive: ok\n");
    return 0;
}
