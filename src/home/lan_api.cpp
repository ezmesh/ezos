#include "lan_api.h"

#include <Preferences.h>
#include <WiFi.h>

#include <cstring>
#include <string>

#include "../mesh/meshcore.h"
#include "battery.h"
#include "companion.h"
#include "idents.h"
#include "keepalive.h"
#include "power.h"
#include "lan_api_proto.h"
#include "lan_log.h"
#include "home_config.h"
#include "home_ota.h"
#include "mailbox.h"
#include "status_proto.h"

namespace lanapi_srv {
namespace {

constexpr const char* kNs = "ezhome";
constexpr uint32_t kClientTimeoutMs = 3000;

MeshCore* g_mesh = nullptr;
bool g_on = false;
bool g_public = false;
String g_token;
String g_chans;

WiFiServer g_server(kPort);
bool g_started = false;
WiFiClient g_client;
uint32_t g_clientSince = 0;
std::string g_buf;

lanapi::TokenBucket g_sendRate(3, 10000);
lanapi::TokenBucket g_authFail(5, 10000);
uint32_t g_sent = 0, g_denied = 0, g_limited = 0;

String getStr(Preferences& p, const char* key) { return p.isKey(key) ? p.getString(key, "") : String(); }

void load() {
    Preferences p;
    if (!p.begin(kNs, true)) return;
    g_on = getStr(p, "api_on") == "1";
    g_public = getStr(p, "api_public") == "1";
    g_token = getStr(p, "api_token");
    g_chans = getStr(p, "api_chans");
    p.end();
}

bool putStr(const char* key, const String& v) {
    Preferences p;
    if (!p.begin(kNs, false)) return false;
    bool ok = v.length() == 0 ? (p.remove(key), true) : p.putString(key, v) == v.length();
    p.end();
    return ok;
}

bool isPrivate(const IPAddress& ip) {
    uint8_t b[4] = {ip[0], ip[1], ip[2], ip[3]};
    return lanapi::isPrivateIpv4(b);
}

void stopServer() {
    if (g_client) g_client.stop();
    g_buf.clear();
    if (g_started) {
        g_server.end();
        g_started = false;
    }
}

void respond(int code, const std::string& json) {
    const char* reason = code == 200 ? "OK" : code == 400 ? "Bad Request" : code == 401 ? "Unauthorized"
                       : code == 403 ? "Forbidden" : code == 404 ? "Not Found" : code == 413 ? "Payload Too Large"
                       : code == 429 ? "Too Many Requests" : code == 503 ? "Service Unavailable" : "Error";
    char head[160];
    int n = snprintf(head, sizeof(head),
                     "HTTP/1.1 %d %s\r\nContent-Type: application/json\r\nContent-Length: %u\r\n"
                     "Connection: close\r\n%s\r\n",
                     code, reason, (unsigned)json.size(),
                     code == 401 ? "WWW-Authenticate: Bearer\r\n" : "");
    g_client.write((const uint8_t*)head, n);
    g_client.write((const uint8_t*)json.data(), json.size());
    g_client.stop();
    g_buf.clear();
}

void error(int code, const char* msg) {
    std::string j = "{\"error\":";
    lanapi::jsonString(j, msg);
    j += '}';
    respond(code, j);
}

void handleSend(const lanapi::Request& rq) {
    lanapi::SendRequest s;
    std::string err;
    if (!lanapi::parseSendJson(rq.body, s, err)) { error(400, err.c_str()); return; }
    if (!idents::exists(s.identity.c_str())) { g_denied++; error(403, "unknown identity"); return; }
    char text[lanapi::kMaxText + 1];
    size_t len = lanapi::sanitizeUtf8((const uint8_t*)s.text.data(), s.text.size(), text, sizeof(text));
    if (len == 0) { error(400, "text empty"); return; }
    uint8_t chIdx = 0;
    bool chPublic = false;
    uint8_t prefix[32];
    size_t prefixLen = 0;
    if (!s.channel.empty()) {
        if (!companion::findChannel(s.channel.c_str(), chIdx, chPublic)) {
            g_denied++;
            error(403, "channel not configured on the node");
            return;
        }
        if (!lanapi::channelAllowed(g_chans.c_str(), s.channel.c_str(), chPublic, g_public)) {
            g_denied++;
            error(403, chPublic ? "public channel not allowed" : "channel not in api channels");
            return;
        }
    } else {
        prefixLen = lanapi::parseHex(s.to.c_str(), prefix, sizeof(prefix));
        if (prefixLen < 2) { error(400, "to: hex pubkey prefix, at least 4 digits"); return; }
    }
    if (!g_sendRate.take(millis())) { g_limited++; error(429, "rate limited"); return; }
    uint32_t id = 0;
    if (!s.channel.empty()) {
        if (!companion::sendChannelText(chIdx, s.identity.c_str(), text, len, &id)) {
            error(503, "send failed (tx queue full?)");
            return;
        }
    } else {
        String e = idents::sendDm(s.identity.c_str(), prefix, prefixLen, text, len, &id);
        if (e.length()) {
            error(e.startsWith("to:") ? 404 : 503, e.c_str());
            return;
        }
    }
    g_sent++;
    char out[48];
    snprintf(out, sizeof(out), "{\"id\":\"%08lx\",\"queued\":true}", (unsigned long)id);
    respond(200, out);
}

constexpr size_t kNodesPage = 16;

// GET /nodes?offset=<n>&limit=<n>: one page of the node table.
void handleNodes(const lanapi::Request& rq) {
    uint32_t offset = 0, limit = kNodesPage;
    lanapi::queryUint(rq.path, "offset", offset);
    lanapi::queryUint(rq.path, "limit", limit);
    if (limit == 0 || limit > kNodesPage) limit = kNodesPage;
    const auto& nodes = g_mesh->getNodes();
    uint32_t now = millis();
    char head[200];
    snprintf(head, sizeof(head), ",\"boot\":%lu,\"uptime_s\":%lu,\"total\":%u,\"offset\":%lu,\"nodes\":[",
             (unsigned long)lanlog::bootId(), (unsigned long)(now / 1000), (unsigned)nodes.size(),
             (unsigned long)offset);
    std::string out = "{\"node\":";
    lanapi::jsonString(out, g_mesh->getIdentity().getNodeName());
    out += head;
    for (size_t i = offset, n = 0; i < nodes.size() && n < limit; i++, n++) {
        const NodeInfo& ni = nodes[i];
        lanapi::NodeSnap s;
        s.hasKey = ni.hasPublicKey;
        memcpy(s.pub, ni.publicKey, sizeof(s.pub));
        s.hash = ni.pathHash;
        lanapi::sanitizeUtf8((const uint8_t*)ni.name, strnlen(ni.name, sizeof(ni.name)), s.name, sizeof(s.name));
        s.role = ni.role;
        s.advTs = ni.advertTimestamp;
        s.ageS = (now - ni.lastSeen) / 1000;
        s.rssi = (int16_t)ni.lastRssi;
        s.snr = ni.lastSnr;
        s.hops = ni.hopCount;
        s.sigValid = ni.sigValid;
        s.hasLoc = ni.hasLocation;
        s.lat = ni.latitude;
        s.lon = ni.longitude;
        if (n > 0) out += ',';
        lanapi::encodeNodeSnap(s, out);
    }
    out += "]}";
    respond(200, out);
}

void handleRequest(const lanapi::Request& rq) {
    // Throttle wrong tokens before comparing, so guessing is slow.
    if (!lanapi::bearerMatches(rq.auth.c_str(), g_token.c_str())) {
        if (!g_authFail.take(millis())) { error(429, "too many failed attempts"); return; }
        g_denied++;
        error(401, "bad or missing token");
        return;
    }
    std::string path = lanapi::pathOnly(rq.path);
    if (path == "/nodes" || path == "/events") {
        if (rq.method != "GET") { error(400, "use GET"); return; }
        if (path == "/nodes") {
            handleNodes(rq);
        } else {
            uint32_t since = 0;
            lanapi::queryUint(rq.path, "since", since);
            std::string out;
            lanlog::eventsSince(since, out);
            respond(200, out);
        }
        return;
    }
    if (path == "/send") {
        if (rq.method != "POST") { error(400, "use POST"); return; }
        handleSend(rq);
        return;
    }
    if (path == "/status") {
        if (rq.method != "GET") { error(400, "use GET"); return; }
        char out[200];
        snprintf(out, sizeof(out),
                 "{\"queue\":%u,\"log_queue\":%u,\"idents\":%u,\"sent\":%lu,\"boot\":%lu,"
                 "\"nodes\":%u,\"heap\":%lu}",
                 (unsigned)g_mesh->getRadio()->getQueueSize(), (unsigned)lanlog::queued(),
                 (unsigned)idents::count(), (unsigned long)g_sent, (unsigned long)lanlog::bootId(),
                 (unsigned)g_mesh->getNodes().size(), (unsigned long)ESP.getFreeHeap());
        std::string body(out, strlen(out) - 1);  // reopen the object
        homestatus::Extras x;
        x.fw = homecfg::firmwareVersion();
        x.ota = homeota::lastResult();
        x.otaAt = x.ota == homestatus::OtaResult::kIdle ? -1 : homeota::lastResultAt();
        x.reset = homeota::resetReason();
        x.mboxCount = (uint32_t)mailbox::count();
        x.away = mailbox::ownerAway();
        homestatus::appendExtras(body, x);
        // Powerbank keep-alive mode and external power losses since boot.
        body += ",\"ka\":\"" + std::string(keepalive::modeText().c_str()) + "\",\"pwrloss\":" +
                std::to_string((unsigned long)battery::powerLossCount());
        // Automatic light sleep (power.h) and the share of the last 10 s
        // spent asleep.
        body += std::string(",\"sleep\":") + (homepower::sleepEnabled() ? "true" : "false") +
                ",\"slept\":" + std::to_string(homepower::sleptPercent());
        body += '}';
        respond(200, body);
        return;
    }
    error(404, "not found");
}

}  // namespace

void begin(MeshCore* mesh) {
    g_mesh = mesh;
    load();
}

void startServer() {
    if (g_started || !g_on || g_token.length() == 0 || WiFi.status() != WL_CONNECTED) return;
    g_server.begin();
    g_server.setNoDelay(true);
    g_started = true;
}

void loop() {
    if (!g_started) {
        // WiFi may come up after `api on`; start then.
        static uint32_t lastTry = 0;
        if (g_on && millis() - lastTry > 5000) {
            lastTry = millis();
            startServer();
        }
        return;
    }
    if (!g_client) {
        WiFiClient c = g_server.accept();
        if (!c) return;
        if (!isPrivate(c.remoteIP())) { c.stop(); return; }
        g_client = c;
        g_clientSince = millis();
        g_buf.clear();
    }
    if (!g_client.connected() && g_client.available() <= 0) {
        g_client.stop();
        g_buf.clear();
        return;
    }
    uint8_t tmp[256];
    int budget = 4;
    while (budget-- > 0 && g_client.available() > 0) {
        int n = g_client.read(tmp, sizeof(tmp));
        if (n <= 0) break;
        g_buf.append((const char*)tmp, n);
        if (g_buf.size() > lanapi::kMaxRequest) break;
    }
    lanapi::Request rq;
    lanapi::Parse r = lanapi::parseRequest(g_buf.data(), g_buf.size(), rq);
    if (r == lanapi::Parse::kOk) handleRequest(rq);
    else if (r == lanapi::Parse::kBad) error(400, "bad request");
    else if (r == lanapi::Parse::kTooLarge) error(413, "request too large");
    else if (millis() - g_clientSince > kClientTimeoutMs) { g_client.stop(); g_buf.clear(); }
}

String statusText() {
    return String("api ") + (g_on ? "on" : "off") + " port=" + kPort + (g_started ? " listening" : "") +
           " token=" + (g_token.length() ? "set" : "unset") +
           " chans=" + (g_chans.length() ? g_chans : String("none")) + " public=" +
           (g_public ? "on" : "off") + " sent=" + g_sent + " denied=" + g_denied + " limited=" + g_limited;
}

bool handleCommand(const String& cmd, const char* args, bool owner, String& reply, bool& ok) {
    if (cmd != "api") return false;
    ok = true;
    if (!owner) { reply = "owner only"; ok = false; return true; }
    String a = args ? String(args) : String();
    a.trim();
    int sp = a.indexOf(' ');
    String sub = sp < 0 ? a : a.substring(0, sp);
    String val = sp < 0 ? String() : a.substring(sp + 1);
    val.trim();
    if (sub.length() == 0) { reply = statusText(); return true; }
    if (sub == "on" || sub == "off") {
        if (sub == "on" && g_token.length() == 0) { reply = "set api token first"; ok = false; return true; }
        ok = putStr("api_on", sub == "on" ? "1" : "");
        if (ok) {
            g_on = sub == "on";
            if (g_on) startServer(); else stopServer();
        }
        reply = ok ? String("api ") + sub : String("nvs write failed");
        return true;
    }
    if (sub == "token") {
        if (val == "clear") val = "";
        if (val.length() && (val.length() < 16 || val.length() > 128 || val.indexOf(' ') >= 0)) {
            reply = "token: 16..128 chars, no spaces";
            ok = false;
            return true;
        }
        ok = putStr("api_token", val);
        if (ok) {
            g_token = val;
            g_sendRate.reset();
            if (val.length() == 0 && g_on) { putStr("api_on", ""); g_on = false; stopServer(); }
        }
        reply = ok ? String(val.length() ? "token set" : "token cleared") : String("nvs write failed");
        return true;
    }
    if (sub == "channels") {
        if (val == "none") val = "";
        if (val.length() > 200) { reply = "list too long"; ok = false; return true; }
        ok = putStr("api_chans", val);
        if (ok) g_chans = val;
        reply = ok ? String("api channels ") + (val.length() ? val : String("none")) : String("nvs write failed");
        return true;
    }
    if (sub == "public") {
        if (val != "on" && val != "off") { reply = "usage: api public on|off"; ok = false; return true; }
        ok = putStr("api_public", val == "on" ? "1" : "");
        if (ok) g_public = val == "on";
        reply = ok ? String("api public ") + val : String("nvs write failed");
        return true;
    }
    reply = "usage: api [on|off|token|channels|public]";
    ok = false;
    return true;
}

}  // namespace lanapi_srv
