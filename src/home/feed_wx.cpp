#include "feed_wx.h"

#include <cmath>
#include <cstdlib>
#include <cstring>

namespace feedwx {
namespace {

const char* findIn(const char* s, const char* end, const char* needle) {
    size_t n = strlen(needle);
    for (const char* p = s; p + n <= end; p++) {
        if (memcmp(p, needle, n) == 0) return p;
    }
    return nullptr;
}

// Parses up to `cap` values of the JSON number array that follows
// "<key>":[ inside [s, end). null entries become NAN. Returns the count,
// or -1 if the key is absent.
int numberArray(const char* s, const char* end, const char* key, double* out, size_t cap) {
    char pat[40];
    size_t kl = strlen(key);
    if (kl + 5 > sizeof(pat)) return -1;
    pat[0] = '"';
    memcpy(pat + 1, key, kl);
    memcpy(pat + 1 + kl, "\":[", 4);
    const char* p = findIn(s, end, pat);
    if (!p) return -1;
    p += kl + 4;
    size_t n = 0;
    char num[32];
    while (p < end && *p != ']') {
        while (p < end && (*p == ' ' || *p == ',')) p++;
        if (p >= end || *p == ']') break;
        size_t k = 0;
        while (p < end && *p != ',' && *p != ']' && k < sizeof(num) - 1) num[k++] = *p++;
        num[k] = '\0';
        if (n < cap) {
            char* e = nullptr;
            double v = strtod(num, &e);
            out[n] = (strcmp(num, "null") == 0 || e == num) ? NAN : v;
            n++;
        }
        // Skip an over-long token's tail.
        while (p < end && *p != ',' && *p != ']') p++;
    }
    return (int)n;
}

uint8_t clampU8(double v, double scale) {
    if (std::isnan(v)) return 255;
    double r = std::lround(v * scale);
    if (r < 0) return 0;
    return r > 255 ? 255 : (uint8_t)r;
}

void put16(uint8_t* p, uint16_t v) { p[0] = v & 0xFF; p[1] = v >> 8; }
void put32(uint8_t* p, uint32_t v) { for (int i = 0; i < 4; i++) p[i] = (uint8_t)(v >> (8 * i)); }
uint16_t get16(const uint8_t* p) { return (uint16_t)(p[0] | (p[1] << 8)); }
uint32_t get32(const uint8_t* p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

}  // namespace

bool coarse(float deg, float limit, int16_t& out10) {
    if (!(deg >= -limit && deg <= limit)) return false;
    out10 = (int16_t)std::lround(deg * 10.0f);
    return true;
}

bool parseOpenMeteo(const char* json, size_t len, Forecast& out) {
    const char* end = json + len;
    // Skip "hourly_units", whose keys repeat the array names.
    const char* s = findIn(json, end, "\"hourly\":{");
    if (!s) return false;
    double t[kMaxHours], v[kMaxHours];
    int n = numberArray(s, end, "time", t, kMaxHours);
    if (n <= 0 || std::isnan(t[0])) return false;
    out.hours = (uint8_t)n;
    out.start = (uint32_t)t[0];
    for (int i = 0; i < n; i++) out.h[i] = Hour{-128, 255, 255, 255};
    int m = numberArray(s, end, "temperature_2m", v, kMaxHours);
    for (int i = 0; i < m && i < n; i++) {
        if (std::isnan(v[i])) continue;
        long r = std::lround(v[i]);
        out.h[i].temp = (int8_t)(r < -127 ? -127 : r > 127 ? 127 : r);
    }
    m = numberArray(s, end, "weather_code", v, kMaxHours);
    for (int i = 0; i < m && i < n; i++) out.h[i].code = clampU8(v[i], 1);
    m = numberArray(s, end, "precipitation", v, kMaxHours);
    for (int i = 0; i < m && i < n; i++) out.h[i].precip = clampU8(v[i], 10);
    m = numberArray(s, end, "wind_speed_10m", v, kMaxHours);
    for (int i = 0; i < m && i < n; i++) out.h[i].wind = clampU8(v[i], 1);
    return true;
}

size_t encode(const Forecast& f, uint8_t* out, size_t cap) {
    size_t hours = f.hours > kMaxHours ? kMaxHours : f.hours;
    size_t need = kHeaderLen + hours * kHourLen;
    if (cap < need) return 0;
    out[0] = kFormat;
    put32(out + 1, f.fetched);
    put32(out + 5, f.start);
    out[9] = (uint8_t)hours;
    put16(out + 10, (uint16_t)f.lat10);
    put16(out + 12, (uint16_t)f.lon10);
    uint8_t* p = out + kHeaderLen;
    for (size_t i = 0; i < hours; i++, p += kHourLen) {
        p[0] = (uint8_t)f.h[i].temp;
        p[1] = f.h[i].code;
        p[2] = f.h[i].precip;
        p[3] = f.h[i].wind;
    }
    return need;
}

bool decode(const uint8_t* buf, size_t len, Forecast& out) {
    if (len < kHeaderLen || buf[0] != kFormat) return false;
    size_t hours = buf[9];
    if (hours > kMaxHours || len != kHeaderLen + hours * kHourLen) return false;
    out.fetched = get32(buf + 1);
    out.start = get32(buf + 5);
    out.hours = (uint8_t)hours;
    out.lat10 = (int16_t)get16(buf + 10);
    out.lon10 = (int16_t)get16(buf + 12);
    const uint8_t* p = buf + kHeaderLen;
    for (size_t i = 0; i < hours; i++, p += kHourLen) {
        out.h[i] = Hour{(int8_t)p[0], p[1], p[2], p[3]};
    }
    return true;
}

}  // namespace feedwx
