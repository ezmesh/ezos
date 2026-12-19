#include "home_config.h"

#include <Preferences.h>
#include <WiFi.h>
#include <time.h>

#include "../hardware/radio.h"
#include "../mesh/meshcore.h"
#include "companion.h"
#include "lan_link.h"

namespace homecfg {
namespace {

constexpr const char* kNs = "ezhome";
constexpr uint32_t kWifiRetryMs = 30 * 1000;
constexpr size_t kLineMax = 160;

MeshCore* g_mesh = nullptr;
char g_line[kLineMax + 1];
size_t g_lineLen = 0;
bool g_lineOverflow = false;

String g_ssid;
String g_pass;
bool g_wifiStarted = false;
bool g_wasConnected = false;
uint32_t g_lastWifiAttempt = 0;

void loadWifi() {
    Preferences prefs;
    if (!prefs.begin(kNs, true)) return;
    g_ssid = prefs.getString("wifi_ssid", "");
    g_pass = prefs.getString("wifi_pass", "");
    prefs.end();
}

bool putString(const char* key, const String& value) {
    Preferences prefs;
    if (!prefs.begin(kNs, false)) return false;
    bool ok = value.length() == 0 ? (prefs.remove(key) || !prefs.isKey(key))
                                  : prefs.putString(key, value) == value.length();
    prefs.end();
    return ok;
}

void startWifi() {
    if (g_ssid.length() == 0) return;
    WiFi.mode(WIFI_STA);
    WiFi.setAutoReconnect(true);
    WiFi.begin(g_ssid.c_str(), g_pass.c_str());
    g_wifiStarted = true;
    g_lastWifiAttempt = millis();
}

// Splits off the first token of `s` (double quotes allowed) into `tok`
// and returns the remainder with leading spaces removed.
const char* nextToken(const char* s, String& tok) {
    tok = "";
    while (*s == ' ') s++;
    if (*s == '"') {
        s++;
        while (*s && *s != '"') tok += *s++;
        if (*s == '"') s++;
    } else {
        while (*s && *s != ' ') tok += *s++;
    }
    while (*s == ' ') s++;
    return s;
}

void printHelp() {
    Serial.println("commands:");
    Serial.println("  wifi <ssid> <pass>   save WiFi and connect (quote SSIDs with spaces)");
    Serial.println("  wifi clear           forget WiFi");
    Serial.println("  name <name>          set node name");
    Serial.println("  link <secret>        set LAN-link secret (min 8 chars)");
    Serial.println("  link off             disable the LAN link");
    Serial.println("  txpower <dBm>        set TX power -9..22 (until reboot)");
    Serial.println("  rfmute on|off        ignore RF receptions (bench test, saved)");
    Serial.println("  status               show status");
}

void cmdWifi(const char* args) {
    String ssid;
    const char* rest = nextToken(args, ssid);
    if (ssid == "clear") {
        putString("wifi_ssid", "");
        putString("wifi_pass", "");
        g_ssid = "";
        g_pass = "";
        WiFi.disconnect(true);
        g_wifiStarted = false;
        Serial.println("ok wifi cleared");
        return;
    }
    if (ssid.length() == 0 || ssid.length() > 32) {
        Serial.println("err usage: wifi <ssid> <pass>");
        return;
    }
    String pass = rest;
    if (pass.length() > 63) {
        Serial.println("err password too long");
        return;
    }
    if (!putString("wifi_ssid", ssid) || !putString("wifi_pass", pass)) {
        Serial.println("err could not save to NVS");
        return;
    }
    g_ssid = ssid;
    g_pass = pass;
    WiFi.disconnect(true);
    startWifi();
    Serial.printf("ok wifi ssid=%s saved, connecting\n", ssid.c_str());
}

void cmdName(const char* args) {
    String name = args;
    name.trim();
    if (name.length() == 0 || name.length() > MAX_NODE_NAME) {
        Serial.printf("err name must be 1..%u chars\n", (unsigned)MAX_NODE_NAME);
        return;
    }
    if (!g_mesh) {
        Serial.println("err mesh not running");
        return;
    }
    Identity& id = const_cast<Identity&>(g_mesh->getIdentity());
    if (id.setNodeName(name.c_str())) {
        Serial.printf("ok name=%s (sent with the next advert)\n", name.c_str());
    } else {
        Serial.println("err could not save name");
    }
}

void cmdLink(const char* args) {
    String secret = args;
    secret.trim();
    if (secret.length() == 0) {
        Serial.println("err usage: link <secret> | link off");
        return;
    }
    if (secret == "off") secret = "";
    bool ok = lanlink::setSecret(secret);
    secret = String();
    if (!ok) {
        Serial.println("err secret must be at least 8 chars (or NVS failed)");
        return;
    }
    Serial.println(lanlink::enabled() ? "ok link secret set" : "ok link off");
}

void cmdTxPower(const char* args) {
    String v = args; v.trim();
    if (!g_mesh || v.length() == 0) {
        Serial.println("err usage: txpower <dBm, -9..22>");
        return;
    }
    int dbm = v.toInt();
    if (dbm < -9 || dbm > 22) {
        Serial.println("err txpower must be -9..22");
        return;
    }
    Radio* r = const_cast<Radio*>(g_mesh->getRadio());
    bool ok = r && r->setTxPower((int8_t)dbm) == RadioResult::OK;
    Serial.printf(ok ? "ok txpower=%d (until reboot)\n" : "err could not set txpower %d\n", dbm);
}

void cmdRfMute(const char* args) {
    String v = args; v.trim();
    if (!g_mesh || (v != "on" && v != "off")) {
        Serial.println("err usage: rfmute on|off");
        return;
    }
    g_mesh->setRfMute(v == "on");
    bool saved = putString("rfmute", v == "on" ? "1" : "0");
    Serial.printf("ok rfmute=%s%s\n", v.c_str(), saved ? " (saved)" : " (not saved)");
}

void cmdStatus() {
    printStatusLine();
    Serial.printf("wifi %s ssid=%s\n", wifiSummary().c_str(),
                  g_ssid.length() ? g_ssid.c_str() : "-");
    Serial.printf("companion tcp=%u client=%s queued=%u\n", (unsigned)companion::kTcpPort,
                  companion::clientConnected() ? "yes" : "no",
                  (unsigned)companion::queuedMessages());
    lanlink::printDetails();
    if (g_mesh && g_mesh->rfMute()) Serial.println("rfmute on");
}

void handleLine(char* line) {
    String cmd;
    const char* args = nextToken(line, cmd);
    if (cmd.length() == 0) return;
    if (cmd == "wifi") cmdWifi(args);
    else if (cmd == "name") cmdName(args);
    else if (cmd == "link") cmdLink(args);
    else if (cmd == "status") cmdStatus();
    else if (cmd == "txpower") cmdTxPower(args);
    else if (cmd == "rfmute") cmdRfMute(args);
    else if (cmd == "help") printHelp();
    else Serial.println("err unknown command (try help)");
}

void pollSerial() {
    while (Serial.available() > 0) {
        int c = Serial.read();
        if (c < 0) break;
        if (c == '\r' || c == '\n') {
            if (g_lineOverflow) {
                Serial.println("err line too long");
            } else if (g_lineLen > 0) {
                g_line[g_lineLen] = '\0';
                handleLine(g_line);
            }
            g_lineLen = 0;
            g_lineOverflow = false;
            // The line may hold a password; wipe it.
            memset(g_line, 0, sizeof(g_line));
        } else if (g_lineLen < kLineMax) {
            g_line[g_lineLen++] = (char)c;
        } else {
            g_lineOverflow = true;
        }
    }
}

void pollWifi() {
    bool connected = WiFi.status() == WL_CONNECTED;
    if (connected && !g_wasConnected) {
        Serial.printf("wifi connected ip=%s\n", WiFi.localIP().toString().c_str());
        // No RTC on the Heltec: take wall-clock time from NTP so message
        // and contact timestamps are real. SET_DEVICE_TIME from the app
        // overrides it.
        configTime(0, 0, "pool.ntp.org", "time.nist.gov");
        companion::startServer();
    } else if (!connected && g_wasConnected) {
        Serial.println("wifi disconnected");
    }
    g_wasConnected = connected;
    // WiFi.setAutoReconnect handles drops; this restarts a join that
    // never succeeded (wrong password, AP down at boot).
    if (!connected && g_ssid.length() > 0 && millis() - g_lastWifiAttempt >= kWifiRetryMs) {
        WiFi.disconnect();
        startWifi();
    }
}

}  // namespace

void begin(MeshCore* mesh) {
    g_mesh = mesh;
    {
        Preferences prefs;
        if (prefs.begin(kNs, true)) {
            if (mesh && prefs.getString("rfmute", "0") == "1") {
                mesh->setRfMute(true);
                Serial.println("rfmute on (saved): ignoring RF receptions");
            }
            prefs.end();
        }
    }
    loadWifi();
    if (g_ssid.length() > 0) {
        Serial.printf("wifi joining ssid=%s\n", g_ssid.c_str());
        startWifi();
    } else {
        Serial.println("wifi not configured (use: wifi <ssid> <pass>)");
    }
}

void loop() {
    pollSerial();
    pollWifi();
}

bool wifiConnected() { return WiFi.status() == WL_CONNECTED; }

String wifiSummary() {
    if (WiFi.status() == WL_CONNECTED) return WiFi.localIP().toString();
    if (g_ssid.length() == 0) return "off";
    return "join";
}

void printStatusLine() {
    if (!g_mesh) {
        Serial.println("status radio=fail");
        return;
    }
    const Radio* r = g_mesh->getRadio();
    Serial.printf("status rx=%lu tx=%lu nodes=%u rssi=%.0f snr=%.1f up=%lu link=%s\n",
                  (unsigned long)g_mesh->getRxCount(), (unsigned long)g_mesh->getTxCount(),
                  (unsigned)g_mesh->getNodes().size(), r->getLastRSSI(), r->getLastSNR(),
                  (unsigned long)(millis() / 1000), lanlink::summary().c_str());
}

}  // namespace homecfg
