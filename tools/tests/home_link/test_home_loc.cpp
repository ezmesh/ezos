// Host test for the `loc` command helpers (src/home/loc_proto.h).
#include "home/loc_proto.h"

#include <cstdio>
#include <cstring>

static int g_fail = 0;
#define CHECK(c) do { if (!(c)) { printf("FAIL %s:%d %s\n", __FILE__, __LINE__, #c); g_fail++; } } while (0)

int main() {
    int32_t v = 0;
    CHECK(homeloc::parseCoord("52.34", 90, v) && v == 52340000);
    CHECK(homeloc::parseCoord("-4.9", 180, v) && v == -4900000);
    CHECK(homeloc::parseCoord("5", 180, v) && v == 5000000);
    CHECK(homeloc::parseCoord("+0.000001", 90, v) && v == 1);
    CHECK(homeloc::parseCoord("90", 90, v) && v == 90000000);
    CHECK(homeloc::parseCoord("-180.0", 180, v) && v == -180000000);
    CHECK(homeloc::parseCoord(".5", 90, v) && v == 500000);
    CHECK(!homeloc::parseCoord("90.000001", 90, v));
    CHECK(!homeloc::parseCoord("181", 180, v));
    CHECK(!homeloc::parseCoord("1.1234567", 90, v));
    CHECK(!homeloc::parseCoord("1e3", 90, v));
    CHECK(!homeloc::parseCoord("abc", 90, v));
    CHECK(!homeloc::parseCoord("", 90, v));
    CHECK(!homeloc::parseCoord("-", 90, v));
    CHECK(!homeloc::parseCoord(".", 90, v));
    CHECK(!homeloc::parseCoord("1.2.3", 90, v));
    CHECK(!homeloc::parseCoord("1000", 180, v));

    CHECK(homeloc::parseStoredE6("47543968", 90, v) && v == 47543968);
    CHECK(!homeloc::parseStoredE6("95000000", 90, v));
    CHECK(!homeloc::parseStoredE6("", 90, v));

    char b[24];
    homeloc::format2(47543968, b, sizeof b); CHECK(strcmp(b, "47.54") == 0);
    homeloc::format2(47545000, b, sizeof b); CHECK(strcmp(b, "47.55") == 0);
    homeloc::format2(-4999999, b, sizeof b); CHECK(strcmp(b, "-5.00") == 0);
    homeloc::format2(-1000, b, sizeof b); CHECK(strcmp(b, "0.00") == 0);
    homeloc::format2(0, b, sizeof b); CHECK(strcmp(b, "0.00") == 0);

    if (g_fail) return 1;
    printf("home loc: ok\n");
    return 0;
}
