// Weather feed codec for the home node (issue #267). Pure C++ so
// tools/tests/home_link/ can run it on the host.
//
// The node fetches an hourly forecast from Open-Meteo (free, no API key)
// and keeps it as one compact record that fits a single mesh admin reply
// (118 bytes of body). Wire format, all integers little-endian:
//
//   [fmt:1 = 1][fetched:4 unix][start:4 unix of the first hour][hours:1]
//   [lat:2 i16 deg*10][lon:2 i16 deg*10]
//   then per hour [temp:1 i8 degC][code:1 WMO weather code]
//                 [precip:1 0.1 mm, 255 = 25.5+][wind:1 km/h, 255 = 255+]
//
// 14 + 4 * 24 = 110 bytes for a 24-hour forecast. Unknown values (JSON
// null) are stored as temp -128, code / precip / wind 255.
#pragma once

#include <cstddef>
#include <cstdint>

namespace feedwx {

constexpr uint8_t kFormat = 1;
constexpr size_t kMaxHours = 24;
constexpr size_t kHeaderLen = 14;
constexpr size_t kHourLen = 4;
constexpr size_t kMaxRecord = kHeaderLen + kMaxHours * kHourLen;  // 110

struct Hour {
    int8_t temp;     // degC, -128 unknown
    uint8_t code;    // WMO weather code, 255 unknown
    uint8_t precip;  // 0.1 mm, 255 unknown / saturated
    uint8_t wind;    // km/h, 255 unknown / saturated
};

struct Forecast {
    uint32_t fetched = 0;  // unix time of the fetch, 0 = none
    uint32_t start = 0;    // unix time of hours[0]
    uint8_t hours = 0;
    int16_t lat10 = 0;
    int16_t lon10 = 0;
    Hour h[kMaxHours];
};

// Rounds a coordinate to 0.1 degree (about 11 km), the precision the node
// stores and sends to Open-Meteo. Returns false when out of range.
bool coarse(float deg, float limit, int16_t& out10);

// Parses an Open-Meteo /v1/forecast response requested with
// hourly=temperature_2m,weather_code,precipitation,wind_speed_10m and
// timeformat=unixtime. Fills start, hours and h[]; leaves fetched and the
// location to the caller. Returns false if "hourly.time" is missing.
bool parseOpenMeteo(const char* json, size_t len, Forecast& out);

// Serialises to the wire format above. Returns the byte count.
size_t encode(const Forecast& f, uint8_t* out, size_t cap);
bool decode(const uint8_t* buf, size_t len, Forecast& out);

}  // namespace feedwx
