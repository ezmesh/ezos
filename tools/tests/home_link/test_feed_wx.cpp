// Host test for the weather feed codec (src/home/feed_wx.h, issue #267).
#include "home/feed_wx.h"

#include <cstdio>
#include <cstring>

static int fails = 0;
#define CHECK(c) do { if (!(c)) { printf("FAIL %s:%d %s\n", __FILE__, __LINE__, #c); fails++; } } while (0)

int main() {
    // Trimmed Open-Meteo response; hourly_units repeats the key names.
    const char* json =
        "{\"latitude\":52.096,\"hourly_units\":{\"time\":\"unixtime\",\"temperature_2m\":\"C\"},"
        "\"hourly\":{\"time\":[1797933600,1797937200,1797940800],"
        "\"temperature_2m\":[6.7,-3.5,null],\"weather_code\":[3,61,95],"
        "\"precipitation\":[0.0,1.24,40.0],\"wind_speed_10m\":[12.3,300,null]}}";
    feedwx::Forecast f;
    CHECK(feedwx::parseOpenMeteo(json, strlen(json), f));
    CHECK(f.hours == 3);
    CHECK(f.start == 1797933600u);
    CHECK(f.h[0].temp == 7 && f.h[1].temp == -4 && f.h[2].temp == -128);
    CHECK(f.h[0].code == 3 && f.h[2].code == 95);
    CHECK(f.h[0].precip == 0 && f.h[1].precip == 12 && f.h[2].precip == 255);
    CHECK(f.h[0].wind == 12 && f.h[1].wind == 255 && f.h[2].wind == 255);

    CHECK(feedwx::coarse(52.0961f, 90, f.lat10) && f.lat10 == 521);
    CHECK(feedwx::coarse(-4.36f, 180, f.lon10) && f.lon10 == -44);
    CHECK(!feedwx::coarse(91.0f, 90, f.lat10));
    f.fetched = 1797934000;
    uint8_t buf[feedwx::kMaxRecord];
    size_t n = feedwx::encode(f, buf, sizeof(buf));
    CHECK(n == feedwx::kHeaderLen + 3 * feedwx::kHourLen);
    CHECK(feedwx::encode(f, buf, n - 1) == 0);
    feedwx::Forecast g;
    CHECK(feedwx::decode(buf, n, g));
    CHECK(g.fetched == f.fetched && g.start == f.start && g.hours == 3);
    CHECK(g.lat10 == 521 && g.lon10 == -44 && g.h[1].temp == -4 && g.h[1].precip == 12);
    CHECK(!feedwx::decode(buf, n - 1, g));

    // A full day fits one mesh admin reply body (118 bytes).
    CHECK(feedwx::kMaxRecord <= 118);
    // Missing hourly block, and a 30-entry array capped at 24.
    CHECK(!feedwx::parseOpenMeteo("{\"hourly_units\":{}}", 19, g));
    char big[1024] = "{\"hourly\":{\"time\":[";
    for (int i = 0; i < 30; i++) snprintf(big + strlen(big), 32, "%s%d", i ? "," : "", 1000 + i);
    strcat(big, "]}}");
    CHECK(feedwx::parseOpenMeteo(big, strlen(big), g) && g.hours == 24 && g.start == 1000);

    if (fails) return 1;
    printf("feed_wx: ok\n");
    return 0;
}
