#include "feeds.h"

#include <HTTPClient.h>
#include <NetworkClientSecure.h>
#include "../util/tls_trust.h"
#include <Preferences.h>

#include <ctime>

#include "admin_proto.h"
#include "feed_wx.h"
#include "home_config.h"
#include "home_ota.h"

namespace feeds {
namespace {

constexpr const char* kNs = "ezhome";
constexpr uint32_t kIntervalMs = 60UL * 60 * 1000;
constexpr uint32_t kRetryMs = 10UL * 60 * 1000;
constexpr uint32_t kManualMinMs = 60UL * 1000;
constexpr size_t kJsonMax = 4096;
constexpr int16_t kUnset = INT16_MIN;

int16_t g_lat10 = kUnset, g_lon10 = kUnset;
int16_t g_fetchLat = kUnset, g_fetchLon = kUnset;  // location of the running fetch
feedwx::Forecast g_wx;            // owned by the loop task
feedwx::Forecast g_wxNew;         // written by the worker
volatile bool g_busy = false;     // worker running
volatile bool g_ready = false;    // worker finished; g_wxNew / g_err valid
volatile bool g_ok = false;
String g_err;                     // loop task only
String g_errNew;                  // written by the worker before g_ready
uint32_t g_lastTry = 0;
bool g_tried = false;
uint32_t g_wanted = 0;            // millis of a manual `wx now`, 0 = none
uint32_t g_lastManual = 0;
bool g_manualUsed = false;

bool haveLoc() { return g_lat10 != kUnset && g_lon10 != kUnset; }

String fmt10(int16_t v) {
    char b[12];
    snprintf(b, sizeof(b), "%s%d.%d", v < 0 ? "-" : "", abs(v) / 10, abs(v) % 10);
    return b;
}

void worker(void*) {
    String url = String("https://api.open-meteo.com/v1/forecast?latitude=") + fmt10(g_fetchLat) +
                 "&longitude=" + fmt10(g_fetchLon) +
                 "&hourly=temperature_2m,weather_code,precipitation,wind_speed_10m"
                 "&forecast_hours=24&timeformat=unixtime&timezone=GMT";
    String err;
    char* buf = (char*)malloc(kJsonMax);
    size_t len = 0;
    if (!buf) {
        err = "no memory";
    } else {
        NetworkClientSecure client;
        tls_trust::verify_server(client);
        HTTPClient http;
        http.setTimeout(15000);
        if (!http.begin(client, url)) {
            err = "http begin";
        } else {
            int code = http.GET();
            if (code != 200) {
                err = "http " + String(code);
            } else {
                NetworkClient* s = http.getStreamPtr();
                uint32_t last = millis();
                int total = http.getSize();
                while ((total < 0 || (int)len < total) && millis() - last < 10000) {
                    int n = s->available();
                    if (n <= 0) {
                        if (!s->connected()) break;
                        vTaskDelay(pdMS_TO_TICKS(10));
                        continue;
                    }
                    if (len + n > kJsonMax) { err = "too large"; break; }
                    int got = s->read((uint8_t*)buf + len, n);
                    if (got < 0) { err = "read error"; break; }
                    len += (size_t)got;
                    last = millis();
                }
            }
            http.end();
        }
    }
    bool ok = false;
    if (err.length() == 0) {
        g_wxNew = feedwx::Forecast();
        ok = feedwx::parseOpenMeteo(buf, len, g_wxNew);
        if (!ok) err = "bad response";
    }
    free(buf);
    g_errNew = err;
    g_ok = ok;
    g_ready = true;
    g_busy = false;
    vTaskDelete(nullptr);
}

bool startFetch() {
    if (g_busy) return false;
    g_busy = true;
    g_fetchLat = g_lat10;
    g_fetchLon = g_lon10;
    g_lastTry = millis();
    g_tried = true;
    if (xTaskCreatePinnedToCore(worker, "feed", 12288, nullptr, 1, nullptr, 0) != pdPASS) {
        g_busy = false;
        g_err = "no memory";
        return false;
    }
    return true;
}

void loadLoc() {
    Preferences p;
    if (!p.begin(kNs, true)) return;
    g_lat10 = p.getShort("wx_lat", kUnset);
    g_lon10 = p.getShort("wx_lon", kUnset);
    p.end();
}

bool saveLoc(int16_t lat, int16_t lon) {
    Preferences p;
    if (!p.begin(kNs, false)) return false;
    bool ok;
    if (lat == kUnset) {
        p.remove("wx_lat");
        p.remove("wx_lon");
        ok = true;
    } else {
        ok = p.putShort("wx_lat", lat) == 2 && p.putShort("wx_lon", lon) == 2;
    }
    p.end();
    if (ok) {
        g_lat10 = lat;
        g_lon10 = lon;
        g_wx = feedwx::Forecast();
        g_tried = false;  // fetch for the new place on the next loop
    }
    return ok;
}

// Runs a `wx` sub-command. Returns the status; `reply` gets the text.
uint8_t wxCommand(const char* args, bool fromOwner, String& reply) {
    String sub, a = args;
    a.trim();
    int sp = a.indexOf(' ');
    sub = sp < 0 ? a : a.substring(0, sp);
    String rest = sp < 0 ? String() : a.substring(sp + 1);
    rest.trim();
    if (sub.length() == 0) { reply = statusText(); return ezadmin::kStOk; }
    if (sub == "now") {
        if (!haveLoc()) { reply = "set a location first: wx loc <lat> <lon>"; return ezadmin::kStErr; }
        if (g_manualUsed && millis() - g_lastManual < kManualMinMs) {
            reply = "wait a minute between fetches";
            return ezadmin::kStErr;
        }
        g_manualUsed = true;
        g_lastManual = millis();
        g_wanted = 1;
        reply = "fetching";
        return ezadmin::kStOk;
    }
    if (sub == "loc" || sub == "off") {
        if (!fromOwner) { reply = "owner only"; return ezadmin::kStDenied; }
        if (sub == "off") {
            if (!saveLoc(kUnset, kUnset)) { reply = "nvs error"; return ezadmin::kStErr; }
            reply = "wx off";
            return ezadmin::kStOk;
        }
        int s2 = rest.indexOf(' ');
        int16_t lat, lon;
        if (s2 < 0 || !feedwx::coarse(rest.substring(0, s2).toFloat(), 90, lat) ||
            !feedwx::coarse(rest.substring(s2 + 1).toFloat(), 180, lon)) {
            reply = "usage: wx loc <lat> <lon> (decimal degrees)";
            return ezadmin::kStErr;
        }
        if (!saveLoc(lat, lon)) { reply = "nvs error"; return ezadmin::kStErr; }
        reply = "wx loc=" + fmt10(lat) + "," + fmt10(lon);
        return ezadmin::kStOk;
    }
    reply = "usage: wx [now|loc <lat> <lon>|off]";
    return ezadmin::kStErr;
}

}  // namespace

void begin() { loadLoc(); }

void loop() {
    if (g_ready) {
        g_ready = false;
        g_err = g_errNew;
        if (g_fetchLat != g_lat10 || g_fetchLon != g_lon10) {
            // The location changed mid-fetch: drop it, refetch.
            g_tried = false;
        } else if (g_ok) {
            g_wx = g_wxNew;
            time_t now = time(nullptr);
            g_wx.fetched = now > 1600000000 ? (uint32_t)now : g_wx.start;
            g_wx.lat10 = g_lat10;
            g_wx.lon10 = g_lon10;
            Serial.printf("wx: fetched %u hours\n", (unsigned)g_wx.hours);
        } else {
            Serial.printf("wx: fetch failed: %s\n", g_err.c_str());
        }
    }
    if (g_busy || !haveLoc() || !homecfg::wifiConnected()) return;
    // One TLS session at a time: the board has no PSRAM.
    if (homeota::state() == homeota::State::kDownloading) return;
    uint32_t now = millis();
    uint32_t wait = g_wx.fetched && g_err.length() == 0 ? kIntervalMs : kRetryMs;
    if (g_wanted || !g_tried || now - g_lastTry >= wait) {
        g_wanted = 0;
        startFetch();
    }
}

String statusText() {
    String s = "wx ";
    if (!haveLoc()) return s + "off";
    s += "loc=" + fmt10(g_lat10) + "," + fmt10(g_lon10);
    if (g_wx.fetched) {
        time_t now = time(nullptr);
        s += " fetched=" + String((unsigned long)g_wx.fetched);
        if (now > 1600000000 && (uint32_t)now >= g_wx.fetched) {
            s += " age=" + String((unsigned long)((uint32_t)now - g_wx.fetched));
        }
        s += " hours=" + String((unsigned)g_wx.hours);
    } else {
        s += " fetched=none";
    }
    if (g_busy) s += " busy";
    if (g_err.length()) s += " err=" + g_err;
    return s;
}

bool handleCommand(const String& cmd, const char* args, bool fromOwner, size_t cap,
                   uint8_t& status, uint8_t* body, size_t& bodyLen) {
    bodyLen = 0;
    auto text = [&](const String& t) {
        bodyLen = t.length() < cap ? t.length() : cap;
        memcpy(body, t.c_str(), bodyLen);
    };
    if (cmd == "feeds") {
        text(statusText());
        status = ezadmin::kStOk;
        return true;
    }
    if (cmd == "wx") {
        String reply;
        status = wxCommand(args, fromOwner, reply);
        text(reply);
        return true;
    }
    if (cmd != "feed") return false;
    String a = args;
    a.trim();
    int sp = a.indexOf(' ');
    String name = sp < 0 ? a : a.substring(0, sp);
    uint32_t since = sp < 0 ? 0 : (uint32_t)strtoul(a.substring(sp + 1).c_str(), nullptr, 10);
    if (name != "wx") { text("unknown feed (have: wx)"); status = ezadmin::kStErr; return true; }
    if (!haveLoc()) { text("wx off: no location set"); status = ezadmin::kStErr; return true; }
    if (!g_wx.fetched) { text("no forecast yet"); status = ezadmin::kStErr; return true; }
    status = ezadmin::kStOk;
    if (g_wx.fetched <= since) return true;  // not newer: empty body
    bodyLen = feedwx::encode(g_wx, body, cap);
    if (!bodyLen) { text("reply too small"); status = ezadmin::kStErr; }
    return true;
}

void uartCommand(const char* args) {
    String reply;
    uint8_t st = wxCommand(args, true, reply);
    Serial.printf("%s %s\n", st == ezadmin::kStOk ? "ok" : "err", reply.c_str());
}

}  // namespace feeds
