#include "home_config.h"

#include <Preferences.h>
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "esp_timer.h"
#include <WiFi.h>
#include <time.h>

#include "../hardware/radio.h"
#include "../mesh/meshcore.h"
#include "../util/ez_crypto.h"
#include "admin.h"
#include "battery.h"
#include "keepalive.h"
#include "power.h"
#include "companion.h"
#include "lan_link.h"
#include "home_ota.h"
#include "feeds.h"
#include "idents.h"
#include "lan_api.h"
#include "lan_log.h"
#include "mailbox.h"
#include "mesh_link.h"
#include "spam_admin.h"
#include "loc_proto.h"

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

// Reason WiFi is held off on purpose (setWifiHold), or empty.
String g_wifiHold;

void startWifi() {
    if (g_ssid.length() == 0 || g_wifiHold.length() > 0) return;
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

// Region table persistence (NVS "regions"): "*:<0|1>" for the wildcard,
// then ";<name>:<0|1>" per region (1 = flood allowed).
bool saveRegions() {
    if (!g_mesh) return false;
    const auto& t = g_mesh->regions();
    String v = String("*:") + (t.wildcardAllowsFlood() ? "1" : "0");
    for (size_t i = 0; i < t.count(); i++) {
        v += ";";
        v += t.at(i).name;
        v += t.at(i).allowFlood ? ":1" : ":0";
    }
    return putString("regions", v);
}

void loadRegions(const String& v) {
    auto& t = g_mesh->regions();
    int start = 0;
    while (start < (int)v.length()) {
        int end = v.indexOf(';', start);
        if (end < 0) end = v.length();
        String item = v.substring(start, end);
        int colon = item.lastIndexOf(':');
        if (colon > 0) {
            String name = item.substring(0, colon);
            bool allow = item.substring(colon + 1) == "1";
            if (name == "*") t.setWildcardFlood(allow);
            else t.put(ezcrypto::sha256, name.c_str(), allow);
        }
        start = end + 1;
    }
}

String regionsText() {
    const auto& t = g_mesh->regions();
    String s = String("* flood=") + (t.wildcardAllowsFlood() ? "allow" : "deny");
    for (size_t i = 0; i < t.count(); i++) {
        s += String("\n") + t.at(i).name + " flood=" + (t.at(i).allowFlood ? "allow" : "deny");
    }
    const char* def = g_mesh->getDefaultScope();
    s += String("\ndefault ") + (def[0] ? def : "<null>");
    return s;
}

void printRegions() {
    if (!g_mesh) return;
    String s = regionsText();
    int start = 0;
    while (start <= (int)s.length()) {
        int end = s.indexOf('\n', start);
        if (end < 0) end = s.length();
        Serial.printf("region %s\n", s.substring(start, end).c_str());
        start = end + 1;
    }
}

void cmdRegion(const char* args) {
    String reply;
    bool ok = true;
    regionCommand(args, true, reply, ok);
    if (ok && reply.indexOf('\n') >= 0) {
        printRegions();
        return;
    }
    Serial.printf("%s %s\n", ok ? "ok" : "err", reply.c_str());
}

void cmdPathHash(const char* args) {
    String v = args; v.trim();
    if (v.length() == 0) {
        Serial.printf("pathhash %u\n", g_mesh ? g_mesh->getOriginHashSize() : 0);
        return;
    }
    int n = v.toInt();
    bool ok = g_mesh && n >= 1 && n <= 3 && g_mesh->setOriginHashSize((uint8_t)n) &&
              putString("pathhash", String(n));
    Serial.printf(ok ? "ok pathhash=%d (saved)\n" : "err pathhash must be 1..3\n", n);
}

const char* loopDetectName(relay::LoopDetect m) {
    switch (m) {
        case relay::LoopDetect::Off: return "off";
        case relay::LoopDetect::Moderate: return "moderate";
        case relay::LoopDetect::Strict: return "strict";
        default: return "minimal";
    }
}

bool parseLoopDetect(const String& v, relay::LoopDetect& out) {
    if (v == "off") out = relay::LoopDetect::Off;
    else if (v == "minimal") out = relay::LoopDetect::Minimal;
    else if (v == "moderate") out = relay::LoopDetect::Moderate;
    else if (v == "strict") out = relay::LoopDetect::Strict;
    else return false;
    return true;
}

// Delay factors are stored as strings ("0.5"); upstream accepts 0..2.
bool parseDelayFactor(const String& v, float& out) {
    if (v.length() == 0) return false;
    float f = v.toFloat();
    if (f == 0.0f && v != "0" && !v.startsWith("0.")) return false;
    if (f < 0.0f || f > 2.0f) return false;
    out = f;
    return true;
}

// `txdelay [f]` / `dtxdelay [f]`: upstream `set txdelay` / `set direct.txdelay`.
void cmdDelay(const char* args, bool direct) {
    const char* name = direct ? "dtxdelay" : "txdelay";
    if (!g_mesh) return;
    relay::Policy& pol = g_mesh->relayPolicy();
    float& field = direct ? pol.directTxDelayFactor : pol.txDelayFactor;
    String v = args; v.trim();
    if (v.length() == 0) {
        Serial.printf("%s %.2f\n", name, field);
        return;
    }
    float f;
    if (!parseDelayFactor(v, f)) {
        Serial.printf("err usage: %s <factor 0..2>\n", name);
        return;
    }
    field = f;
    Serial.printf(putString(name, String(f, 2)) ? "ok %s=%.2f (saved)\n" : "err %s=%.2f not saved\n", name, f);
}

// `floodmax [all unscoped advert]`: upstream flood.max / flood.max.unscoped /
// flood.max.advert. Stored as "all,unscoped,advert" in NVS "floodmax".
void cmdFloodMax(const char* args) {
    if (!g_mesh) return;
    relay::Policy& pol = g_mesh->relayPolicy();
    String v = args; v.trim();
    if (v.length() == 0) {
        Serial.printf("floodmax all=%u unscoped=%u advert=%u\n", (unsigned)pol.floodMax,
                      (unsigned)pol.floodMaxUnscoped, (unsigned)pol.floodMaxAdvert);
        return;
    }
    int a = -1, u = -1, ad = -1;
    if (sscanf(v.c_str(), "%d %d %d", &a, &u, &ad) != 3 || a < 0 || a > 64 || u < 0 || u > 64 ||
            ad < 0 || ad > 64) {
        Serial.println("err usage: floodmax <all> <unscoped> <advert> (0..64 hops each)");
        return;
    }
    pol.floodMax = (uint8_t)a;
    pol.floodMaxUnscoped = (uint8_t)u;
    pol.floodMaxAdvert = (uint8_t)ad;
    bool ok = putString("floodmax", String(a) + "," + String(u) + "," + String(ad));
    Serial.println(ok ? "ok floodmax saved" : "err floodmax not saved");
}

void cmdLoopDetect(const char* args) {
    if (!g_mesh) return;
    relay::Policy& pol = g_mesh->relayPolicy();
    String v = args; v.trim();
    if (v.length() == 0) {
        Serial.printf("loopdetect %s\n", loopDetectName(pol.loopDetect));
        return;
    }
    relay::LoopDetect m;
    if (!parseLoopDetect(v, m)) {
        Serial.println("err usage: loopdetect off|minimal|moderate|strict");
        return;
    }
    pol.loopDetect = m;
    bool ok = putString("loopdet", v);
    Serial.printf("%s loopdetect=%s\n", ok ? "ok" : "err (not saved)", v.c_str());
}

// `af [f]`: upstream `set af`, airtime factor; duty cycle = 1 / (1 + f).
// Stored in NVS "af". Default Radio::kDefaultAirtimeFactor (9 = 10 %).
void cmdAirtimeFactor(const char* args) {
    if (!g_mesh) return;
    Radio* radio = g_mesh->getRadio();
    String v = args; v.trim();
    if (v.length() == 0) {
        float f = radio->getAirtimeFactor();
        Serial.printf("af %.2f (duty %.1f%%, budget %lu ms)\n", f, 100.0f / (1.0f + f),
                      (unsigned long)radio->getTxBudgetMs());
        return;
    }
    float f = v.toFloat();
    if ((f == 0.0f && v != "0" && !v.startsWith("0.")) || f < 0.0f || f > 100.0f) {
        Serial.println("err usage: af <factor 0..100> (duty = 1/(1+af))");
        return;
    }
    radio->setAirtimeFactor(f);
    Serial.printf(putString("af", String(f, 2)) ? "ok af=%.2f (saved)\n" : "err af=%.2f not saved\n", f);
}

void loadRelayPolicy(Preferences& prefs) {
    String af = prefs.getString("af", "");
    if (af.length() > 0) {
        float f = af.toFloat();
        if (f >= 0.0f && f <= 100.0f) g_mesh->getRadio()->setAirtimeFactor(f);
    }
    relay::Policy& pol = g_mesh->relayPolicy();
    float f;
    if (parseDelayFactor(prefs.getString("txdelay", ""), f)) pol.txDelayFactor = f;
    if (parseDelayFactor(prefs.getString("dtxdelay", ""), f)) pol.directTxDelayFactor = f;
    int a, u, ad;
    String fm = prefs.getString("floodmax", "");
    if (sscanf(fm.c_str(), "%d,%d,%d", &a, &u, &ad) == 3 && a >= 0 && a <= 64 && u >= 0 &&
            u <= 64 && ad >= 0 && ad <= 64) {
        pol.floodMax = (uint8_t)a;
        pol.floodMaxUnscoped = (uint8_t)u;
        pol.floodMaxAdvert = (uint8_t)ad;
    }
    relay::LoopDetect m;
    if (parseLoopDetect(prefs.getString("loopdet", ""), m)) pol.loopDetect = m;
}

void printHelp() {
    Serial.println("commands:");
    Serial.println("  wifi <ssid> <pass>   save WiFi and connect (quote SSIDs with spaces)");
    Serial.println("  wifi clear           forget WiFi");
    Serial.println("  name <name>          set node name");
    Serial.println("  link <secret>        set LAN-link secret (min 8 chars)");
    Serial.println("  link off             disable the LAN link");
    Serial.println("  link                 LAN link and mesh fallback status");
    Serial.println("  link mesh on|off     mailbox sync over the mesh when the LAN is down (saved)");
    Serial.println("  link lanoff on|off   test: act as if the LAN were down (not saved)");
    Serial.println("  txpower <dBm>        set TX power -9..22 (saved)");
    Serial.println("  rfmute on|off        ignore RF receptions (bench test, saved)");
    Serial.println("  repeat on|off        enable / disable repeating (saved)");
    Serial.println("  batt                 battery reading and ADC_CTRL mode");
    Serial.println("  batt ctrl auto|high|low  divider switch polarity (saved)");
    Serial.println("  power                keep-alive mode and power-loss count");
    Serial.println("  power keepalive off|on|<period_s> [<burst_ms>]  powerbank keep-alive (saved)");
    Serial.println("  power stats          CPU load, light-sleep share, WiFi power save");
    Serial.println("  power sleep on|off   automatic light sleep (saved, default off;");
    Serial.println("                       the first bytes of a UART line are lost while asleep)");
    Serial.println("  power wifips min|max WiFi modem sleep (saved, default min)");
    Serial.println("  power wifi on|off|auto <pct>|night <HH-HH>  planned WiFi-off (saved, default on):");
    Serial.println("                       off below a battery level, or in a local-time window");
    Serial.println("  power tz [<POSIX TZ>]  time zone of the night window (saved)");
    Serial.println("  pathhash [1-3]       path hash bytes for packets we originate (saved)");
    Serial.println("  txdelay [f]          flood repeat delay factor, 0..2 (saved, default 0.5)");
    Serial.println("  dtxdelay [f]         direct forward delay factor, 0..2 (saved, default 0.3)");
    Serial.println("  floodmax [a u ad]    flood hop limits all/unscoped/advert (saved, 64 64 8)");
    Serial.println("  af [f]               airtime factor, duty = 1/(1+af) (saved, default 9 = 10%)");
    Serial.println("  loopdetect [mode]    off|minimal|moderate|strict (saved, default minimal)");
    Serial.println("  loc                  advertised position (rounded to 2 decimals)");
    Serial.println("  loc clear | loc <lat> <lon>  clear / set it, then one zero-hop advert");
    Serial.println("  region               list flood regions and the default scope");
    Serial.println("  region put|remove <name>   add / delete a region (saved)");
    Serial.println("  region allowf|denyf <name|*>  allow / deny flood forwarding (saved)");
    Serial.println("  region default <name|<null>>  scope for floods we originate (saved)");
    Serial.println("  region watch [<name>|clear] / unwatch <name>  recognise a region in logs only");
    Serial.println("  oled [secs]          OLED off after secs idle, 0 = always on (saved)");
    Serial.println("  companion [on|off]   MeshCore companion server on TCP 5000 (saved, default off)");
    Serial.println("  pair                 open pairing window (or press PRG)");
    Serial.println("  pair ok | pair no    accept / reject the pending pairing");
    Serial.println("  admins               list admin keys");
    Serial.println("  unpair               forget admins, contacts and mail");
    Serial.println("  mbox                 mailbox state");
    Serial.println("  spam [status|list]   relay spam filter state and counters");
    Serial.println("  spam name list|add|del <Name|Prefix#>  channel sender-name rules (# = digits)");
    Serial.println("  spam text list|add|del <phrase>  channel text rules (* = any, \"word\" = whole word)");
    Serial.println("  spam mode off|block|allow, spam chan all|none|firsthop (allow mode)");
    Serial.println("  spam advert <burst> <secs>, spam src <burst> <per_min>, spam malformed on|off, spam reset");
    Serial.println("  block|allow <hex> [hours]   list a pubkey (64 hex) or path hash (2-6 hex)");
    Serial.println("  unblock|disallow <hex>      remove it");
    Serial.println("  wx                   weather feed state");
    Serial.println("  wx loc <lat> <lon>   weather location, rounded to 0.1 deg (saved)");
    Serial.println("  wx off | wx now      forget the location / fetch now");
    Serial.println("  chan [list]          channels ch0..ch7 (keys never shown)");
    Serial.println("  chan add <name> [hex32] | chan del <name>   add (no key: #name hashtag key) / remove");
    Serial.println("  ident [list] | ident add|del <name>   extra identities (max 4, saved)");
    Serial.println("  ident advert <name> [now|<min>]   advert now / every <min> (0 = off, >= 30)");
    Serial.println("  log                  LAN log push state");
    Serial.println("  log url <url>|clear, log token <t>|clear, log on|off (default off)");
    Serial.println("  log channels <a,b|*|none>, log dms on|off");
    Serial.println("  api                  send API state (HTTP port 5003)");
    Serial.println("  api token <t>|clear, api on|off, api channels <a,b|*|none>, api public on|off");
    Serial.println("  version              firmware version");
    Serial.println("  update               firmware update state");
    Serial.println("  update check|now [main|test] [force]  check / install the release build");
    Serial.println("  update channel main|test   release channel (saved, default test)");
    Serial.println("  update auto on|off   check for updates daily (saved, default off)");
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
    if (setNodeName(name)) {
        Serial.printf("ok name=%s (sent with the next advert)\n", name.c_str());
    } else {
        Serial.printf("err name must be 1..%u chars (or save failed)\n", (unsigned)MAX_NODE_NAME);
    }
}

void cmdLink(const char* args) {
    String secret = args;
    secret.trim();
    if (secret.length() == 0) {
        lanlink::printDetails();
        meshlink::printDetails();
        return;
    }
    // Sub-commands are shorter than the minimum secret length (8), so
    // they cannot be mistaken for a secret.
    if (secret.startsWith("mesh ") || secret.startsWith("lanoff ")) {
        bool mesh = secret.startsWith("mesh ");
        String v = secret.substring(mesh ? 5 : 7);
        v.trim();
        secret = String();
        if (v != "on" && v != "off") {
            Serial.println(mesh ? "err usage: link mesh on|off" : "err usage: link lanoff on|off");
            return;
        }
        if (mesh) {
            if (!meshlink::setEnabled(v == "on")) { Serial.println("err NVS failed"); return; }
        } else {
            lanlink::setLanOff(v == "on");
        }
        Serial.println("ok " + meshlink::statusText());
        return;
    }
    if (secret == "off") secret = "";
    bool ok = setLinkSecret(secret);
    secret = String();
    if (!ok) {
        Serial.println("err secret must be at least 8 chars (or NVS failed)");
        return;
    }
    Serial.println(lanlink::enabled() ? "ok link secret set" : "ok link off");
}

void cmdTxPower(const char* args) {
    String v = args; v.trim();
    if (v.length() == 0) {
        Serial.println("err usage: txpower <dBm, -9..22>");
        return;
    }
    int dbm = v.toInt();
    Serial.printf(setTxPower(dbm) ? "ok txpower=%d (saved)\n" : "err txpower must be -9..22\n", dbm);
}

void cmdOnOff(const char* args, const char* what, bool (*setter)(bool)) {
    String v = args; v.trim();
    if (v != "on" && v != "off") {
        Serial.printf("err usage: %s on|off\n", what);
        return;
    }
    bool ok = setter(v == "on");
    Serial.printf("%s %s=%s\n", ok ? "ok" : "err", what, v.c_str());
}

void cmdOled(const char* args) {
    String v = args; v.trim();
    if (v.length() == 0) {
        Serial.printf("oled timeout=%lu s%s\n", (unsigned long)oledTimeoutS(),
                      oledTimeoutS() == 0 ? " (always on)" : "");
        return;
    }
    long secs = v.toInt();
    if ((secs == 0 && v != "0") || secs < 0 || secs > 86400) {
        Serial.println("err usage: oled <seconds 0..86400, 0 = always on>");
        return;
    }
    Serial.println(setOledTimeout(uint32_t(secs)) ? "ok oled timeout saved" : "err could not save to NVS");
}

void cmdCompanion(const char* args) {
    String v = args; v.trim();
    if (v == "on" || v == "off") {
        bool ok = companion::setEnabled(v == "on");
        Serial.println(ok ? (v == "on" ? "ok companion on (tcp 5000, private LAN clients only)"
                                       : "ok companion off")
                          : "err could not save to NVS");
    } else if (v.length() == 0) {
        Serial.printf("companion %s\n", companion::enabled() ? "on" : "off");
    } else {
        Serial.println("err usage: companion [on|off]");
    }
}

void cmdPair(const char* args) {
    String v = args; v.trim();
    if (v.length() == 0) {
        homeadmin::openPairWindow();
        Serial.println("ok pairing window open for 120 s");
    } else if (v == "ok") {
        Serial.println(homeadmin::confirmPending() ? "ok paired" : "err no pending pairing request");
    } else if (v == "no") {
        homeadmin::rejectPending();
        Serial.println("ok pending pairing rejected");
    } else {
        Serial.println("err usage: pair | pair ok | pair no");
    }
}

void cmdStatus() {
    printStatusLine();
    Serial.printf("wifi %s ssid=%s\n", wifiSummary().c_str(),
                  g_ssid.length() ? g_ssid.c_str() : "-");
    Serial.printf("companion %s tcp=%u client=%s queued=%u\n",
                  companion::enabled() ? "on" : "off", (unsigned)companion::kTcpPort,
                  companion::clientConnected() ? "yes" : "no",
                  (unsigned)companion::queuedMessages());
    lanlink::printDetails();
    if (g_mesh && g_mesh->rfMute()) Serial.println("rfmute on");
    Serial.printf("repeat %s txpower=%d\n", g_mesh && g_mesh->isRepeaterMode() ? "on" : "off", txPower());
    if (g_mesh) {
        const RadioConfig& rc = g_mesh->getRadio()->getConfig();
        Serial.printf("radio freq=%.3f bw=%.1f sf=%u cr=%u pathhash=%u\n", rc.frequency, rc.bandwidth,
                      (unsigned)rc.spreadingFactor, (unsigned)rc.codingRate,
                      (unsigned)g_mesh->getOriginHashSize());
        const relay::Policy& pol = g_mesh->relayPolicy();
        Serial.printf("relay af=%.2f budget=%lums txdelay=%.2f dtxdelay=%.2f floodmax=%u/%u/%u loopdetect=%s\n",
                      g_mesh->getRadio()->getAirtimeFactor(),
                      (unsigned long)g_mesh->getRadio()->getTxBudgetMs(),
                      pol.txDelayFactor, pol.directTxDelayFactor, (unsigned)pol.floodMax,
                      (unsigned)pol.floodMaxUnscoped, (unsigned)pol.floodMaxAdvert,
                      loopDetectName(pol.loopDetect));
        printRegions();
    }
    homeadmin::printAdmins();
    Serial.println(homespam::statusText());
    mailbox::printDetails();
    Serial.println(homeota::statusText());
    Serial.println(feeds::statusText());
    Serial.println(lanlog::statusText());
    Serial.println(lanapi_srv::statusText());
    Serial.println(idents::statusText());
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
    else if (cmd == "rfmute") cmdOnOff(args, "rfmute", setRfMute);
    else if (cmd == "repeat") cmdOnOff(args, "repeat", setRepeat);
    else if (cmd == "region") cmdRegion(args);
    else if (cmd == "loc") {
        String reply;
        bool ok = true;
        locCommand(args, true, reply, ok);  // the UART acts as the owner
        Serial.printf("%s %s\n", ok ? "ok" : "err", reply.c_str());
    }
    else if (cmd == "pathhash") cmdPathHash(args);
    else if (cmd == "txdelay") cmdDelay(args, false);
    else if (cmd == "dtxdelay") cmdDelay(args, true);
    else if (cmd == "floodmax") cmdFloodMax(args);
    else if (cmd == "loopdetect") cmdLoopDetect(args);
    else if (cmd == "af") cmdAirtimeFactor(args);
    else if (cmd == "pair") cmdPair(args);
    else if (cmd == "oled") cmdOled(args);
    else if (cmd == "companion") cmdCompanion(args);
    else if (cmd == "admins") homeadmin::printAdmins();
    else if (cmd == "unpair") { homeadmin::unpairAll(); Serial.println("ok unpaired"); }
    else if (cmd == "mbox") mailbox::printDetails();
    else if (cmd == "update") homeota::uartCommand(args);
    else if (cmd == "wx") feeds::uartCommand(args);
    else if (cmd == "batt") {
        String reply;
        bool ok = battery::handleCommand(args, true, reply);
        Serial.println(ok ? reply : "err " + reply);
    }
    else if (cmd == "power") {
        String reply;
        bool ok = true;  // the UART acts as the owner
        if (!homepower::handleCommand(args, true, reply, ok)) ok = keepalive::handleCommand(args, true, reply);
        Serial.println(ok ? reply : "err " + reply);
    }
    else if (cmd == "help") printHelp();
    else if (cmd == "spam" || cmd == "block" || cmd == "unblock" || cmd == "allow" || cmd == "disallow") {
        // The UART is physical access: it acts as the owner.
        String reply;
        bool ok = true;
        homespam::handleCommand(cmd, args, true, reply, ok);
        Serial.printf("%s %s\n", ok ? "ok" : "err", reply.c_str());
    }
    else if (cmd == "log" || cmd == "ident" || cmd == "api" || cmd == "chan") {
        // LAN log, extra identities, send API and channels (issue #576).
        // The UART acts as the owner.
        String reply;
        bool ok = true;
        if (!lanlog::handleCommand(cmd, args, true, reply, ok) &&
                !idents::handleCommand(cmd, args, true, reply, ok) &&
                !lanapi_srv::handleCommand(cmd, args, true, reply, ok)) {
            companion::handleChanCommand(cmd, args, true, reply, ok);
        }
        Serial.printf("%s %s\n", ok ? "ok" : "err", reply.c_str());
    }
    else if (cmd == "version") Serial.printf("version %s\n", firmwareVersion());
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
                noteActivity();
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
        // may nudge it by a few minutes once it is valid.
        // configTzTime keeps the node's time zone (`power tz`), which the
        // `power wifi night` window is read in; time() stays UTC.
        configTzTime(homepower::timeZone().c_str(), "pool.ntp.org", "time.nist.gov");
        // A (re)join restores Arduino's default modem sleep; a keep-alive
        // that wants power save off re-applies that itself.
        if (!keepalive::holdingAwake()) homepower::applyWifiPs();
        companion::startServer();
    } else if (!connected && g_wasConnected) {
        Serial.println("wifi disconnected");
    }
    g_wasConnected = connected;
    // WiFi.setAutoReconnect handles drops; this restarts a join that
    // never succeeded (wrong password, AP down at boot).
    if (!connected && g_ssid.length() > 0 && g_wifiHold.length() == 0
        && millis() - g_lastWifiAttempt >= kWifiRetryMs) {
        WiFi.disconnect();
        startWifi();
    }
}

}  // namespace

// `loc` command: show, set or clear the position advertised in ADVERTs
// (NVS "lua_storage" adv_home_lat / adv_home_lon, decimal-e6 strings,
// read by readBroadcastHome() in meshcore.cpp). Shared by the UART and
// the admin channel; reading is open, changes need the owner. Replies
// show the position rounded to 2 decimals, never full precision. After
// a change one zero-hop ADVERT goes out so neighbours update.
bool locCommand(const char* args, bool owner, String& reply, bool& ok) {
    ok = true;
    String a1, a2, extra;
    const char* rest = nextToken(args ? args : "", a1);
    rest = nextToken(rest, a2);
    nextToken(rest, extra);
    if (a1.length() == 0) {
        Preferences prefs;
        String la, lo;
        if (prefs.begin("lua_storage", true)) {
            la = prefs.getString("adv_home_lat", "");
            lo = prefs.getString("adv_home_lon", "");
            prefs.end();
        }
        int32_t lat = 0, lon = 0;
        if (!homeloc::parseStoredE6(la.c_str(), 90, lat) || !homeloc::parseStoredE6(lo.c_str(), 180, lon)) {
            reply = "loc none";
            return true;
        }
        char b1[16], b2[16];
        homeloc::format2(lat, b1, sizeof b1);
        homeloc::format2(lon, b2, sizeof b2);
        reply = String("loc ") + b1 + " " + b2 + " (rounded)";
        return true;
    }
    if (!owner) { reply = "owner only"; ok = false; return true; }
    Preferences prefs;
    if (a1 == "clear" && a2.length() == 0) {
        if (!prefs.begin("lua_storage", false)) { reply = "NVS failure"; ok = false; return true; }
        prefs.remove("adv_home_lat");
        prefs.remove("adv_home_lon");
        ok = !prefs.isKey("adv_home_lat") && !prefs.isKey("adv_home_lon");
        prefs.end();
        reply = ok ? "loc none" : "NVS failure";
    } else {
        int32_t lat = 0, lon = 0;
        if (extra.length() || !homeloc::parseCoord(a1.c_str(), 90, lat) ||
                !homeloc::parseCoord(a2.c_str(), 180, lon)) {
            reply = "usage: loc | loc clear | loc <lat> <lon> (decimal degrees, max 6 decimals)";
            ok = false;
            return true;
        }
        if (!prefs.begin("lua_storage", false)) { reply = "NVS failure"; ok = false; return true; }
        String ls(lat), ns(lon);
        ok = prefs.putString("adv_home_lat", ls) == ls.length() &&
             prefs.putString("adv_home_lon", ns) == ns.length();
        prefs.end();
        char b1[16], b2[16];
        homeloc::format2(lat, b1, sizeof b1);
        homeloc::format2(lon, b2, sizeof b2);
        reply = ok ? String("loc ") + b1 + " " + b2 + " (rounded)" : String("NVS failure");
    }
    if (ok && g_mesh) g_mesh->sendAnnounce(false);  // zero-hop, not a flood
    return true;
}

// Upstream CommonCLI region subset (put, remove, allowf, denyf, default)
// plus the log-only watch list (lan_log.h). Shared by the UART and the
// admin channel; listing is open, changes need the owner.
bool regionCommand(const char* args, bool owner, String& reply, bool& ok) {
    ok = true;
    if (!g_mesh) { reply = "no mesh"; ok = false; return true; }
    String sub, name;
    const char* rest = nextToken(args ? args : "", sub);
    nextToken(rest, name);
    if (sub == "watch" || sub == "unwatch") {
        lanlog::handleCommand("region", args, owner, reply, ok);
        return true;
    }
    if (sub.length() == 0 || sub == "list" || (sub == "default" && name.length() == 0)) {
        reply = regionsText();
        return true;
    }
    if (!owner) { reply = "owner only"; ok = false; return true; }
    auto& t = g_mesh->regions();
    if (sub == "put") {
        ok = t.put(ezcrypto::sha256, name.c_str(), true);
    } else if (sub == "remove") {
        ok = name != g_mesh->getDefaultScope() && t.remove(name.c_str());
    } else if (sub == "allowf" || sub == "denyf") {
        bool allow = sub == "allowf";
        if (name == "*") t.setWildcardFlood(allow);
        else ok = t.setFlood(name.c_str(), allow);
    } else if (sub == "default") {
        String v = name == "<null>" ? "" : name;
        ok = g_mesh->setDefaultScope(v.c_str()) && putString("scope", v.length() ? v : String("*"));
    } else {
        reply = "usage: region [list|put|remove|allowf|denyf|default|watch|unwatch] <name>";
        ok = false;
        return true;
    }
    if (ok) ok = saveRegions();
    reply = ok ? String("saved") : String("bad name, unknown region, full table or NVS failure");
    return true;
}

void begin(MeshCore* mesh) {
    g_mesh = mesh;
    {
        Preferences prefs;
        if (prefs.begin(kNs, true)) {
            if (mesh && prefs.getString("rfmute", "0") == "1") {
                mesh->setRfMute(true);
                Serial.println("rfmute on (saved): ignoring RF receptions");
            }
            if (mesh && prefs.getString("repeat", "1") == "0") {
                mesh->setRepeaterMode(false);
                Serial.println("repeat off (saved)");
            }
            if (mesh) {
                // Defaults: MeshCore NL (2-byte path hashes, region "nl").
                int ph = prefs.getString("pathhash", "2").toInt();
                if (ph >= 1 && ph <= 3) mesh->setOriginHashSize((uint8_t)ph);
                loadRegions(prefs.getString("regions", ""));
                String sc = prefs.getString("scope", "nl");
                mesh->setDefaultScope(sc == "*" ? "" : sc.c_str());
                loadRelayPolicy(prefs);
            }
            String tx = prefs.getString("txpower", "");
            if (mesh && tx.length() > 0) {
                int dbm = tx.toInt();
                if (dbm >= -9 && dbm <= 22) {
                    mesh->getRadio()->setTxPower((int8_t)dbm);
                    Serial.printf("txpower %d (saved)\n", dbm);
                }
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

bool setNodeName(const String& name) {
    if (!g_mesh || name.length() == 0 || name.length() > MAX_NODE_NAME) return false;
    for (size_t i = 0; i < name.length(); i++) {
        char c = name[i];
        if (c < 0x20 || c > 0x7E) return false;
    }
    Identity& id = const_cast<Identity&>(g_mesh->getIdentity());
    return id.setNodeName(name.c_str());
}

bool setTxPower(int dbm) {
    if (!g_mesh || dbm < -9 || dbm > 22) return false;
    if (g_mesh->getRadio()->setTxPower((int8_t)dbm) != RadioResult::OK) return false;
    return putString("txpower", String(dbm));
}

static uint32_t g_oledTimeoutS = kOledTimeoutDefaultS;
static bool g_oledLoaded = false;
static volatile uint32_t g_lastActivity = 0;

uint32_t oledTimeoutS() {
    if (!g_oledLoaded) {
        g_oledLoaded = true;
        Preferences prefs;
        if (prefs.begin(kNs, true)) {
            String v = prefs.getString("oled_to", "");
            if (v.length() > 0) g_oledTimeoutS = uint32_t(v.toInt());
            prefs.end();
        }
    }
    return g_oledTimeoutS;
}

bool setOledTimeout(uint32_t secs) {
    if (!putString("oled_to", String(secs))) return false;
    g_oledTimeoutS = secs;
    g_oledLoaded = true;
    noteActivity();
    return true;
}

void noteActivity() { g_lastActivity = millis(); }
uint32_t lastActivityMs() { return g_lastActivity; }

int txPower() { return g_mesh ? g_mesh->getRadio()->getConfig().txPower : 0; }

bool setRfMute(bool on) {
    if (!g_mesh) return false;
    g_mesh->setRfMute(on);
    return putString("rfmute", on ? "1" : "0");
}

bool setRepeat(bool on) {
    if (!g_mesh) return false;
    g_mesh->setRepeaterMode(on);
    return putString("repeat", on ? "1" : "0");
}

bool setLinkSecret(const String& secret) { return lanlink::setSecret(secret); }

const char* firmwareVersion() {
#ifdef EZOS_BUILD_SHA
    static char buf[40];
    if (!buf[0]) {
        bool dirty = strstr(EZOS_BUILD_SHA, "-dirty") != nullptr;
        // Test and local versions already end in "+test.<sha7>" /
        // "+dev.<sha7>" (scripts/build_version.py); only main releases
        // need the commit appended.
        if (strchr(EZOS_VERSION, '+')) {
            snprintf(buf, sizeof(buf), "%s%s", EZOS_VERSION, dirty ? "-dirty" : "");
        } else {
            snprintf(buf, sizeof(buf), "%s+%.7s%s", EZOS_VERSION, EZOS_BUILD_SHA,
                     dirty ? "-dirty" : "");
        }
    }
    return buf;
#elif defined(EZOS_VERSION)
    return EZOS_VERSION;
#else
    return "unknown";
#endif
}

String statusText() {
    if (!g_mesh) return "radio=fail";
    char buf[448];
    const Radio* r = g_mesh->getRadio();
    snprintf(buf, sizeof(buf),
             "name=%s rx=%lu tx=%lu nodes=%u rssi=%.0f snr=%.1f up=%lu repeat=%s rfmute=%s "
             "txpower=%d wifi=%s link=%s mbox=%u away=%s admins=%u %s %s fw=%s ota=%s reset=%s",
             g_mesh->getIdentity().getNodeName(), (unsigned long)g_mesh->getRxCount(),
             (unsigned long)g_mesh->getTxCount(), (unsigned)g_mesh->getNodes().size(),
             r->getLastRSSI(), r->getLastSNR(), (unsigned long)(millis() / 1000),
             g_mesh->isRepeaterMode() ? "on" : "off", g_mesh->rfMute() ? "on" : "off", txPower(),
             wifiSummary().c_str(), lanlink::summary().c_str(), (unsigned)mailbox::count(),
             mailbox::ownerAway() ? "yes" : "no", (unsigned)homeadmin::adminCount(),
             battery::statusFragment().c_str(), keepalive::statusFragment().c_str(), firmwareVersion(),
             homestatus::otaResultName(homeota::lastResult()), homeota::resetReason());
    return String(buf);
}

bool wifiConnected() { return WiFi.status() == WL_CONNECTED; }

bool wifiConfigured() { return g_ssid.length() > 0; }

void setWifiHold(const char* reason) {
    String want = reason ? reason : "";
    if (want == g_wifiHold) return;
    bool was = g_wifiHold.length() > 0;
    g_wifiHold = want;
    if (want.length() > 0 && !was) {
        Serial.printf("wifi off (%s)\n", want.c_str());
        WiFi.disconnect(true);
        WiFi.mode(WIFI_OFF);
        g_wifiStarted = false;
    } else if (want.length() == 0) {
        Serial.println("wifi on again");
        startWifi();
    }
}

bool wifiHeld() { return g_wifiHold.length() > 0; }

String wifiSummary() {
    if (g_wifiHold.length() > 0) return "off(" + g_wifiHold + ")";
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
    Serial.printf("status rx=%lu tx=%lu nodes=%u rssi=%.0f snr=%.1f up=%lu link=%s fw=%s"
                  " ota=%s reset=%s mbox=%u away=%s %s %s %s\n",
                  (unsigned long)g_mesh->getRxCount(), (unsigned long)g_mesh->getTxCount(),
                  (unsigned)g_mesh->getNodes().size(), r->getLastRSSI(), r->getLastSNR(),
                  (unsigned long)(millis() / 1000), lanlink::summary().c_str(), firmwareVersion(),
                  homestatus::otaResultName(homeota::lastResult()), homeota::resetReason(),
                  (unsigned)mailbox::count(), mailbox::ownerAway() ? "yes" : "no",
                  homepower::statusFragment().c_str(), battery::statusFragment().c_str(), keepalive::statusFragment().c_str());
}

}  // namespace homecfg
