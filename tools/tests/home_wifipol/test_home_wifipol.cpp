// Host tests for src/home/wifi_policy_proto.h. Build and run with run.sh.
#include <cstdio>
#include <cstring>

#include "home/wifi_policy_proto.h"

using namespace homewifi;

static int g_fail = 0;
#define CHECK(c) do { if (!(c)) { printf("FAIL %s:%d %s\n", __FILE__, __LINE__, #c); g_fail++; } } while (0)

static bool roundTrip(const char* in, const char* expect) {
    Policy p;
    if (!parse(in, p)) return false;
    char buf[24];
    format(p, buf, sizeof buf);
    if (strcmp(buf, expect) != 0) { printf("  got '%s' want '%s'\n", buf, expect); return false; }
    Policy again;
    return parse(buf, again) && again.mode == p.mode && again.pct == p.pct
        && again.fromH == p.fromH && again.toH == p.toH;
}

static void testParse() {
    CHECK(roundTrip("on", "on"));
    CHECK(roundTrip(" off \n", "off"));
    CHECK(roundTrip("auto 30", "auto:30"));
    CHECK(roundTrip("auto 30%", "auto:30"));
    CHECK(roundTrip("auto:5", "auto:5"));
    CHECK(roundTrip("night 01-07", "night:01-07"));
    CHECK(roundTrip("night 1-7", "night:01-07"));
    CHECK(roundTrip("night 23-6", "night:23-06"));
    Policy p;
    p.mode = Mode::kNight;
    const char* bad[] = {"", "auto", "auto ", "auto 4", "auto 91", "auto x", "auto 30 5", "auto -3",
                         "night", "night 01", "night 01-", "night -07", "night 24-07", "night 05-05",
                         "night 1-7-9", "nights 1-7", "offf", "ON", "auto30", "night01-07", "1-7"};
    for (const char* b : bad) {
        if (parse(b, p)) { printf("  accepted '%s'\n", b); g_fail++; }
    }
    CHECK(!parse(nullptr, p));
    CHECK(p.mode == Mode::kNight);   // untouched by failed parses
}

static void testAuto() {
    Policy p;
    CHECK(parse("auto 30", p));
    Inputs in;
    // No battery reading: stay on, and come back on.
    CHECK(!decide(p, in, false));
    CHECK(!decide(p, in, true));
    in.battValid = true;
    in.battPct = 30;
    CHECK(!decide(p, in, false));      // at the threshold: still on
    in.battPct = 29;
    CHECK(decide(p, in, false));
    in.battPct = 34;
    CHECK(decide(p, in, true));        // hysteresis: stays off below 35
    CHECK(!decide(p, in, false));      // but does not turn off at 34
    in.battPct = 35;
    CHECK(!decide(p, in, true));
    CHECK(expectedOffSeconds(p, in) == 0);
}

static void testNight() {
    Policy p;
    CHECK(parse("night 01-07", p));
    Inputs in;
    in.localHour = 3;
    CHECK(!decide(p, in, false));      // clock not set: on
    CHECK(expectedOffSeconds(p, in) == 0);
    in.timeValid = true;
    CHECK(decide(p, in, false));
    in.localHour = 0;
    CHECK(!decide(p, in, true));
    in.localHour = 1;
    CHECK(decide(p, in, false));
    CHECK(expectedOffSeconds(p, in) == 6 * 3600);
    in.localHour = 6;
    in.localMinute = 59;
    CHECK(decide(p, in, true));
    CHECK(expectedOffSeconds(p, in) == 60);
    in.localHour = 7;
    in.localMinute = 0;
    CHECK(!decide(p, in, true));
    CHECK(expectedOffSeconds(p, in) == 0);

    CHECK(parse("night 23-06", p));    // wraps midnight
    in.localHour = 22; CHECK(!decide(p, in, false));
    in.localHour = 23; CHECK(decide(p, in, false));
    CHECK(expectedOffSeconds(p, in) == 7 * 3600);
    in.localHour = 0;  CHECK(decide(p, in, true));
    in.localHour = 5;  in.localMinute = 30; CHECK(decide(p, in, true));
    CHECK(expectedOffSeconds(p, in) == 1800);
    in.localHour = 6;  CHECK(!decide(p, in, true));
}

static void testManual() {
    Policy p;
    Inputs in;
    CHECK(!decide(p, in, false));
    CHECK(!decide(p, in, true));
    CHECK(parse("off", p));
    CHECK(decide(p, in, false));
    CHECK(expectedOffSeconds(p, in) == 0);
    CHECK(!strcmp(reasonName(Mode::kOff), "manual"));
    CHECK(!strcmp(reasonName(Mode::kAuto), "auto"));
    CHECK(!strcmp(reasonName(Mode::kNight), "night"));
}

int main() {
    testParse();
    testAuto();
    testNight();
    testManual();
    if (g_fail) { printf("%d failure(s)\n", g_fail); return 1; }
    printf("home_wifipol: ok\n");
    return 0;
}
