#include "lan_log.h"
#include "battery.h"

#include <HTTPClient.h>
#include <NetworkClientSecure.h>
#include <Preferences.h>
#include <WiFi.h>

#include <cstring>
#include <ctime>

#include "../mesh/meshcore.h"
#include "../util/ez_crypto.h"
#include "home_ota.h"
#include "lan_api_proto.h"
#include "lan_link.h"
#include "mailbox_store.h"
#include "scope_tag.h"
#include "stats_proto.h"
#include "traffic_proto.h"
#include "companion.h"

namespace lanlog {
namespace {

constexpr const char* kNs = "ezhome";
constexpr size_t kRing = 32;
constexpr size_t kBatchEvents = 8;
constexpr size_t kBatchBytes = 4096;
// Node events wait while this many slots are still pending (see lan_log.h).
constexpr size_t kNodeDeferAt = kRing * 3 / 4;
constexpr uint32_t kNodeIntervalMs = 5 * 60 * 1000;
constexpr size_t kSinceEvents = 8;
constexpr size_t kSinceBytes = 4096;

MeshCore* g_mesh = nullptr;
bool g_on = false;
bool g_dms = false;
bool g_nodes = false;
bool g_stats = false;
homestats::StatsAgg g_agg;
uint32_t g_statsEvents = 0;
uint32_t g_boot = 0;
uint32_t g_nodeEvents = 0, g_nodeDeferred = 0;
lanapi::NodeRate<64> g_nodeRate;
String g_url;
String g_token;
String g_chans;

lanapi::EventRing<kRing> g_ring;

// Regions recognised when tagging but never used for forwarding
// (`region watch`, NVS rg_watch, comma-separated). MeshCore never sees
// this table.
constexpr size_t kMaxWatch = 16;
scope::RegionTable<kMaxWatch> g_watch;
String g_watchCsv;
// RF floods first heard in the current stats interval, by scopetag::Kind.
uint32_t g_floods[3] = {};
// Per-key packet counts of the current stats interval (traffic_proto.h).
// 8 parts of kTrafficRows rows at most, so one interval never takes more
// than 8 ring slots.
constexpr size_t kTrafficParts = 8;
hometraffic::Table<kTrafficParts * lanapi::kTrafficRows> g_traffic;
uint32_t g_trafficEvents = 0, g_trafficDeferred = 0;
// ANON_REQ per (sender key prefix, dest hash); 4 parts of kAnonRows max.
constexpr size_t kAnonParts = 4;
hometraffic::AnonTable<kAnonParts * lanapi::kAnonRows> g_anon;

// Worker hand-off. The loop task fills Job and starts the task; the task
// only touches its Job and sets g_done / g_okNew / g_errNew last.
struct Job {
    lanapi::Url url;
    std::string token;
    std::string body;
};
volatile bool g_busy = false;
volatile bool g_done = false;
volatile bool g_okNew = false;
String g_errNew;
uint32_t g_inflightSeq = 0;
uint32_t g_failures = 0;
uint32_t g_nextTry = 0;
uint32_t g_sent = 0;
String g_err;

bool sha256Fn(const uint8_t* d, size_t n, uint8_t out[32]) { return ezcrypto::sha256(d, n, out); }

String getStr(Preferences& p, const char* key) { return p.isKey(key) ? p.getString(key, "") : String(); }

void load() {
    Preferences p;
    if (!p.begin(kNs, true)) return;
    g_url = getStr(p, "log_url");
    g_token = getStr(p, "log_token");
    g_chans = getStr(p, "log_chans");
    g_on = getStr(p, "log_on") == "1";
    g_dms = getStr(p, "log_dms") == "1";
    g_nodes = getStr(p, "log_nodes") == "1";
    g_stats = getStr(p, "log_stats") == "1";
    g_watchCsv = getStr(p, "rg_watch");
    p.end();
    scopetag::loadWatch(sha256Fn, g_watch, g_watchCsv.c_str());
}

// Tags e with the packet's route, transport code and scope.
scopetag::Kind tag(lanapi::Event& e, uint8_t route, uint16_t code, uint8_t payloadType,
                   const uint8_t* payload, size_t len) {
    if (!scopetag::isTransport(route)) code = 0;
    e.route = route;
    e.tcode = code;
    if (!g_mesh) {
        snprintf(e.scope, sizeof(e.scope), code ? "unknown" : "none");
        return code ? scopetag::Kind::kUnknown : scopetag::Kind::kNone;
    }
    return scopetag::classify(ezcrypto::hmacSha256, g_mesh->regions(), g_watch, route, code, payloadType,
                              payload, len, e.scope);
}

// Counts starts in NVS. Read-modify-write once per boot; if NVS fails
// the boot id stays 0 and events go out without seq / boot.
void bumpBoot() {
    Preferences p;
    if (!p.begin(kNs, false)) return;
    uint32_t b = p.getUInt("log_boot", 0) + 1;
    if (b == 0) b = 1;
    if (p.putUInt("log_boot", b) == sizeof(uint32_t)) g_boot = b;
    p.end();
}

bool putStr(const char* key, const String& v) {
    Preferences p;
    if (!p.begin(kNs, false)) return false;
    bool ok = v.length() == 0 ? (p.remove(key), true) : p.putString(key, v) == v.length();
    p.end();
    return ok;
}

uint8_t hopsOf(const ParsedPacket& in) {
    return in.pathHashSize ? (uint8_t)(in.pathLen / in.pathHashSize) : 0;
}

bool active() { return g_on && g_url.length() > 0; }

void worker(void* arg) {
    Job* job = (Job*)arg;
    String err;
    IPAddress ip;
    uint8_t lit[4];
    bool ok = false;
    if (lanapi::parseIpv4(job->url.host.c_str(), lit)) {
        ip = IPAddress(lit[0], lit[1], lit[2], lit[3]);
    } else if (!WiFi.hostByName(job->url.host.c_str(), ip)) {
        err = "dns";
    }
    if (err.length() == 0) {
        uint8_t b[4] = {ip[0], ip[1], ip[2], ip[3]};
        if (!lanapi::isPrivateIpv4(b)) err = "not a private LAN address";
    }
    if (err.length() == 0) {
        HTTPClient http;
        http.setTimeout(8000);
        http.setConnectTimeout(5000);
        http.setReuse(false);
        NetworkClient plain;
        NetworkClientSecure tls;
        bool begun;
        if (job->url.https) {
            // LAN only; there is no CA to check a home server against.
            tls.setInsecure();
            begun = http.begin(tls, ip.toString(), job->url.port, job->url.path.c_str(), true);
        } else {
            begun = http.begin(plain, ip.toString(), job->url.port, job->url.path.c_str(), false);
        }
        if (!begun) {
            err = "http begin";
        } else {
            http.addHeader("Content-Type", "application/json");
            if (!job->token.empty()) {
                http.addHeader("Authorization", String("Bearer ") + job->token.c_str());
            }
            int code = http.POST((uint8_t*)job->body.data(), job->body.size());
            if (code >= 200 && code < 300) ok = true;
            else err = "http " + String(code);
            http.end();
        }
    }
    // Wipe the token copy before freeing.
    for (auto& c : job->token) c = 0;
    delete job;
    g_errNew = err;
    g_okNew = ok;
    g_done = true;
    g_busy = false;
    vTaskDelete(nullptr);
}

void startPost() {
    lanapi::Url url;
    if (!lanapi::parseUrl(g_url.c_str(), url)) {
        g_err = "bad url";
        g_nextTry = millis() + lanapi::backoffMs(g_failures++);
        return;
    }
    Job* job = new (std::nothrow) Job();
    if (!job) return;
    job->url = url;
    job->token = g_token.c_str();
    uint32_t last = 0;
    char node[24];
    snprintf(node, sizeof(node), "%s", g_mesh ? g_mesh->getIdentity().getNodeName() : "");
    if (lanapi::encodeBatch(g_ring, node, kBatchEvents, kBatchBytes, job->body, last, g_boot) == 0) {
        delete job;
        return;
    }
    g_inflightSeq = last;
    g_busy = true;
    g_done = false;
    if (xTaskCreatePinnedToCore(worker, "lanlog", 8192, job, 1, nullptr, 0) != pdPASS) {
        g_busy = false;
        delete job;
        g_err = "no memory";
        g_nextTry = millis() + lanapi::backoffMs(g_failures++);
    }
}

void push(lanapi::Event& e, const ParsedPacket& in) {
    e.rssi = (int16_t)in.rssi;
    e.snr = in.snr;
    e.hops = hopsOf(in);
    e.id = packetId(in.payload, in.payloadLen);
    tag(e, in.routeType, in.transportCode, in.payloadType, in.payload, in.payloadLen);
    g_ring.push(e);
}

String urlSummary() {
    lanapi::Url u;
    if (g_url.length() == 0) return "unset";
    if (!lanapi::parseUrl(g_url.c_str(), u)) return "invalid";
    return String(u.https ? "https://" : "http://") + u.host.c_str() + ":" + u.port;
}

// Totals since boot that the 5-minute stats are taken from.
homestats::Counters counters() {
    homestats::Counters c;
    if (!g_mesh) return c;
    c.rx = g_mesh->getRxCount();
    c.tx = g_mesh->getTxCount();
    c.relay = g_mesh->getRelayCount();
    c.lanRx = g_mesh->getLanRxCount();
    c.lanTx = lanlink::packetsSent();
    c.dup = g_mesh->getDupCount();
    c.lanSupp = g_mesh->getLanSuppressedCount();
    c.malformed = g_mesh->getMalformedCount();
    const RadioMonitor& m = g_mesh->getRadio()->monitor;
    c.crc = m.crc_errors;
    c.rxAirUs = m.rx_us_total;
    c.txAirUs = m.tx_us_total;
    for (int i = 0; i < 16; i++) c.types[i] = m.types[i];
    return c;
}

// Drains the traffic table into kTraffic events for the interval that
// just closed (same dur / up / ts as its stats event). Deferred like node
// events while the ring is backed up, so they never push out messages;
// the seq numbers are still used up.
void pushTraffic(const lanapi::StatsObs& o, uint32_t ts) {
    size_t rows = g_traffic.size();
    uint8_t parts = (uint8_t)((rows + lanapi::kTrafficRows - 1) / lanapi::kTrafficRows);
    if (parts == 0) parts = 1;
    for (uint8_t part = 0; part < parts; part++) {
        if (g_ring.pending() >= kNodeDeferAt) {
            g_ring.skip();
            g_trafficDeferred++;
            continue;
        }
        lanapi::Event e;
        e.type = lanapi::EventType::kTraffic;
        lanapi::TrafficObs& t = e.traffic;
        t.durS = o.durS;
        t.upS = o.upS;
        t.part = part;
        t.parts = parts;
        t.overflow = g_traffic.overflow() > 0xFFFF ? 0xFFFF : (uint16_t)g_traffic.overflow();
        t.n = 0;
        size_t used = 0;
        for (size_t i = part * lanapi::kTrafficRows; i < rows && t.n < lanapi::kTrafficRows; i++) {
            const hometraffic::Row& r = g_traffic.at(i);
            t.kind[t.n] = r.kind;
            t.key[t.n] = r.key;
            t.count[t.n] = r.n;
            t.n++;
            if ((r.kind >> 4) != hometraffic::kChan) continue;
            const char* name = companion::channelNameForHash(r.key);
            if (!name || strpbrk(name, ",=")) continue;
            char item[48];
            int w = snprintf(item, sizeof(item), "%s%02x=%s", used ? "," : "", r.key, name);
            if (w > 0 && used + (size_t)w < sizeof(e.text) && (size_t)w < sizeof(item)) {
                memcpy(e.text + used, item, (size_t)w + 1);
                used += (size_t)w;
            }
        }
        e.ts = ts;
        g_ring.push(e);
        g_trafficEvents++;
    }
    g_traffic.clear();
    size_t arows = g_anon.size();
    uint8_t aparts = (uint8_t)((arows + lanapi::kAnonRows - 1) / lanapi::kAnonRows);
    for (uint8_t part = 0; part < aparts; part++) {
        if (g_ring.pending() >= kNodeDeferAt) {
            g_ring.skip();
            g_trafficDeferred++;
            continue;
        }
        lanapi::Event e;
        e.type = lanapi::EventType::kAnon;
        lanapi::AnonObs& t = e.anon;
        t.durS = o.durS;
        t.upS = o.upS;
        t.part = part;
        t.parts = aparts;
        t.overflow = g_anon.overflow() > 0xFFFF ? 0xFFFF : (uint16_t)g_anon.overflow();
        t.n = 0;
        for (size_t i = part * lanapi::kAnonRows; i < arows && t.n < lanapi::kAnonRows; i++) {
            const hometraffic::AnonRow& r = g_anon.at(i);
            memcpy(t.pub[t.n], r.pub, 8);
            t.dest[t.n] = r.dest;
            t.count[t.n] = r.n;
            t.n++;
        }
        e.ts = ts;
        g_ring.push(e);
        g_trafficEvents++;
    }
    g_anon.clear();
}

// Closes the interval when it is due. Runs whether or not stats are
// pushed, so the first event after `log stats on` covers a whole interval
// and noise samples never pile up.
void statsTick() {
    if (!g_mesh) return;
    uint32_t now = millis();
    if (!g_agg.started()) {
        g_agg.start(now, counters());
        g_mesh->getRadio()->monitor.takeNoise();
        g_traffic.clear();
        g_anon.clear();
        return;
    }
    if (!g_agg.due(now)) return;
    RadioMonitor::NoiseAcc na = g_mesh->getRadio()->monitor.takeNoise();
    homestats::Noise n;
    n.min = na.min;
    n.max = na.max;
    n.sum = na.sum;
    n.n = na.n;
    lanapi::StatsObs o = g_agg.close(now, counters(), n, ESP.getFreeHeap(), ESP.getMinFreeHeap(), now / 1000);
    if (battery::valid()) {
        o.battMv = (uint16_t)battery::millivolts();
        o.battPct = (uint8_t)battery::percent();
        o.battChg = (uint8_t)battery::charge();
    }
    if (!active() || !g_stats) { g_traffic.clear(); g_anon.clear(); return; }
    lanapi::Event e;
    e.type = lanapi::EventType::kStats;
    e.stats = o;
    for (int i = 0; i < 3; i++) {
        e.floods[i] = g_floods[i] > 0xFFFF ? 0xFFFF : (uint16_t)g_floods[i];
        g_floods[i] = 0;
    }
    time_t t = time(nullptr);
    e.ts = t > 1577836800 ? (uint32_t)t : 0;  // 0 until NTP has set the clock
    g_ring.push(e);
    g_statsEvents++;
    pushTraffic(o, e.ts);
}

}  // namespace

uint32_t packetId(const uint8_t* payload, size_t len) { return ezmbox::entryId(sha256Fn, payload, len); }

void begin(MeshCore* mesh) {
    g_mesh = mesh;
    load();
    bumpBoot();
    if (mesh) {
        mesh->setAdvertHook([](const NodeInfo& n, const MeshPacket& p, const RxMetadata& m, bool lan) {
            logNode(n, p, m, lan);
        });
    }
}

uint32_t bootId() { return g_boot; }

void eventsSince(uint32_t since, std::string& out) {
    char node[24];
    snprintf(node, sizeof(node), "%s", g_mesh ? g_mesh->getIdentity().getNodeName() : "");
    lanapi::encodeSince(g_ring, node, g_boot, since, kSinceEvents, kSinceBytes, out);
}

void logNode(const NodeInfo& n, const MeshPacket& packet, const RxMetadata& meta, bool fromLan) {
    if (!active() || !g_nodes || !n.hasPublicKey) return;
    char name[sizeof(n.name) + 1];
    size_t nl = strnlen(n.name, sizeof(n.name));
    memcpy(name, n.name, nl);
    name[nl] = 0;
    uint32_t sig = lanapi::nodeSig(name, n.role, n.hasLocation, n.latitude, n.longitude);
    if (!g_nodeRate.allow(n.publicKey, sig, millis(), kNodeIntervalMs)) return;
    if (g_ring.pending() >= kNodeDeferAt) {
        g_ring.skip();
        g_nodeDeferred++;
        return;
    }
    lanapi::Event e;
    e.type = lanapi::EventType::kNode;
    lanapi::sanitizeUtf8((const uint8_t*)name, nl, e.from, sizeof(e.from));
    lanapi::NodeObs& o = e.obs;
    memcpy(o.pub, n.publicKey, sizeof(o.pub));
    o.role = n.role;
    o.sigValid = n.sigValid;
    o.viaLan = fromLan;
    o.hasLoc = n.hasLocation;
    o.lat = n.latitude;
    o.lon = n.longitude;
    o.pathHashSize = packet.pathHashSize;
    o.pathLen = packet.pathLen > sizeof(o.path) ? sizeof(o.path) : packet.pathLen;
    memcpy(o.path, packet.path, o.pathLen);
    e.ts = n.advertTimestamp;
    // A LAN copy carries the peer's RF metrics, not ours: send none.
    e.rssi = fromLan ? 0 : (int16_t)meta.rssi;
    e.snr = fromLan ? 0 : meta.snr;
    e.hops = packet.hopCount();
    e.id = packetId(packet.payload, packet.payloadLen);
    tag(e, packet.getRouteType(), packet.transportCodes[0], packet.getPayloadType(), packet.payload,
        packet.payloadLen);
    g_ring.push(e);
    g_nodeEvents++;
}

void loop() {
    statsTick();
    if (g_done) {
        g_done = false;
        if (g_okNew) {
            g_ring.markSent(g_inflightSeq);
            g_failures = 0;
            g_sent++;
            g_err = "";
            g_nextTry = millis();
        } else {
            g_err = g_errNew;
            g_nextTry = millis() + lanapi::backoffMs(g_failures++);
        }
    }
    if (g_busy || !active() || g_ring.pending() == 0) return;
    if (WiFi.status() != WL_CONNECTED) return;
    // An OTA download needs the heap and the network more than a log push.
    if (homeota::state() == homeota::State::kDownloading) return;
    if ((int32_t)(millis() - g_nextTry) < 0) return;
    startPost();
}

void logChannel(const char* name, bool isPublic, const uint8_t* plain, size_t len, uint32_t ts,
                const ParsedPacket& in) {
    if (!active() || !lanapi::channelAllowed(g_chans.c_str(), name, isPublic, true)) return;
    lanapi::Event e;
    e.type = lanapi::EventType::kChannel;
    lanapi::sanitizeUtf8((const uint8_t*)name, strlen(name), e.channel, sizeof(e.channel));
    // "<sender>: <text>"; a message without the separator has no sender.
    size_t split = 0;
    for (size_t i = 0; i + 1 < len && i < sizeof(e.from); i++) {
        if (plain[i] == ':' && plain[i + 1] == ' ') { split = i; break; }
    }
    if (split > 0) {
        lanapi::sanitizeUtf8(plain, split, e.from, sizeof(e.from));
        lanapi::sanitizeUtf8(plain + split + 2, len - split - 2, e.text, sizeof(e.text));
    } else {
        lanapi::sanitizeUtf8(plain, len, e.text, sizeof(e.text));
    }
    e.ts = ts;
    push(e, in);
}

void logDm(const char* to, const NodeInfo& from, const uint8_t* text, size_t len, uint32_t ts,
           const ParsedPacket& in) {
    if (!active() || !g_dms) return;
    lanapi::Event e;
    e.type = lanapi::EventType::kDm;
    lanapi::sanitizeUtf8((const uint8_t*)to, strlen(to), e.to, sizeof(e.to));
    lanapi::sanitizeUtf8((const uint8_t*)from.name, strnlen(from.name, sizeof(from.name)), e.from,
                         sizeof(e.from));
    for (int i = 0; i < 6; i++) snprintf(e.fromKey + 2 * i, 3, "%02x", from.publicKey[i]);
    lanapi::sanitizeUtf8(text, len, e.text, sizeof(e.text));
    e.ts = ts;
    push(e, in);
}

void logMailbox(size_t n) {
    if (!active()) return;
    lanapi::Event e;
    e.type = lanapi::EventType::kMbox;
    e.mbox.n = (uint32_t)n;
    time_t t = time(nullptr);
    e.ts = t > 1577836800 ? (uint32_t)t : 0;  // 0 until NTP has set the clock
    g_ring.push(e);
}

void logWifi(bool off, uint8_t reason, uint32_t maxS) {
    if (!active()) return;
    lanapi::Event e;
    e.type = lanapi::EventType::kWifi;
    e.wifi.off = off ? 1 : 0;
    e.wifi.reason = reason;
    e.wifi.maxS = maxS;
    time_t t = time(nullptr);
    e.ts = t > 1577836800 ? (uint32_t)t : 0;  // 0 until NTP has set the clock
    g_ring.push(e);
    // Go out at once, not after a retry backoff left by an earlier failure.
    g_nextTry = millis();
}

bool idle() { return !g_busy && !g_done && (!active() || g_ring.pending() == 0); }

void noteFirstSeen(const MeshPacket& packet, bool fromLan) {
    if (fromLan || !active() || !g_stats) return;
    uint8_t route = packet.getRouteType();
    hometraffic::Pkt tp;
    tp.type = packet.getPayloadType();
    tp.route = route;
    tp.hashSize = packet.pathHashSize ? packet.pathHashSize : 1;
    tp.hops = packet.hopCount();
    if ((size_t)tp.hops * tp.hashSize > packet.pathLen) tp.hops = (uint8_t)(packet.pathLen / tp.hashSize);
    tp.path = packet.path;
    tp.payload = packet.payload;
    tp.payloadLen = packet.payloadLen;
    g_traffic.note(tp);
    g_anon.note(tp);
    if (!scopetag::isFlood(route)) return;
    lanapi::Event e;
    scopetag::Kind k = tag(e, route, packet.transportCodes[0], packet.getPayloadType(), packet.payload,
                           packet.payloadLen);
    g_floods[(int)k]++;
}

size_t queued() { return g_ring.pending(); }

String watchText() {
    String s = "region watch";
    if (g_watch.count() == 0) return s + " none";
    for (size_t i = 0; i < g_watch.count(); i++) s += String(" ") + g_watch.at(i).name;
    return s;
}

String statusText() {
    String s = String("log ") + (g_on ? "on" : "off") + " url=" + urlSummary() +
               " token=" + (g_token.length() ? "set" : "unset") +
               " chans=" + (g_chans.length() ? g_chans : String("none")) +
               " dms=" + (g_dms ? "on" : "off") + " nodes=" + (g_nodes ? "on" : "off") +
               " stats=" + (g_stats ? "on" : "off") +
               " q=" + g_ring.pending() + " kept=" + g_ring.size() + " seq=" + g_ring.lastSeq() +
               " watch=" + (g_watchCsv.length() ? g_watchCsv : String("none")) + " boot=" + g_boot + " sent=" + g_sent + " drop=" + g_ring.dropped() +
               " nodeev=" + g_nodeEvents + " statsev=" + g_statsEvents + " trafficev=" + g_trafficEvents + " tdeferred=" + g_trafficDeferred + " deferred=" + g_nodeDeferred + " fail=" + g_failures;
    if (g_err.length()) s += " err=" + g_err;
    return s;
}

namespace {

bool saveWatch() {
    String v;
    for (size_t i = 0; i < g_watch.count(); i++) {
        if (i) v += ",";
        v += g_watch.at(i).name;
    }
    if (!putStr("rg_watch", v)) return false;
    g_watchCsv = v;
    return true;
}

// region watch [<name>|clear] | region unwatch <name>. Only these two
// subcommands; the rest of `region` (forwarding) is homecfg's.
bool watchCommand(const char* args, bool owner, String& reply, bool& ok) {
    String a = args ? String(args) : String();
    a.trim();
    int sp = a.indexOf(' ');
    String sub = sp < 0 ? a : a.substring(0, sp);
    String val = sp < 0 ? String() : a.substring(sp + 1);
    val.trim();
    if (sub != "watch" && sub != "unwatch") return false;
    ok = true;
    if (sub == "watch" && val.length() == 0) { reply = watchText(); return true; }
    if (!owner) { reply = "owner only"; ok = false; return true; }
    if (sub == "watch" && val == "clear") {
        g_watch.clear();
    } else if (sub == "watch") {
        if (!scope::validName(val.c_str())) { reply = "bad region name"; ok = false; return true; }
        if (g_watch.find(val.c_str()) < 0 && g_watch.count() >= kMaxWatch) {
            reply = "watch list full (16)";
            ok = false;
            return true;
        }
        g_watch.put(sha256Fn, val.c_str(), false);
    } else if (!g_watch.remove(val.c_str())) {
        reply = "not watched";
        ok = false;
        return true;
    }
    if (!saveWatch()) { reply = "nvs write failed"; ok = false; return true; }
    reply = watchText();
    return true;
}

}  // namespace

bool handleCommand(const String& cmd, const char* args, bool owner, String& reply, bool& ok) {
    if (cmd == "region") return watchCommand(args, owner, reply, ok);
    if (cmd != "log") return false;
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
        if (sub == "on" && g_url.length() == 0) { reply = "set log url first"; ok = false; return true; }
        ok = putStr("log_on", sub == "on" ? "1" : "");
        if (ok) g_on = sub == "on";
        if (ok && !g_on) g_ring.clear();
        reply = ok ? String("log ") + sub : String("nvs write failed");
        return true;
    }
    if (sub == "url") {
        if (val == "clear") val = "";
        lanapi::Url u;
        if (val.length() && (val.length() > 160 || !lanapi::parseUrl(val.c_str(), u))) {
            reply = "usage: log url http(s)://host[:port]/path";
            ok = false;
            return true;
        }
        uint8_t ip[4];
        if (val.length() && lanapi::parseIpv4(u.host.c_str(), ip) && !lanapi::isPrivateIpv4(ip)) {
            reply = "not a private LAN address";
            ok = false;
            return true;
        }
        ok = putStr("log_url", val);
        if (ok) { g_url = val; g_failures = 0; g_nextTry = millis(); g_err = ""; }
        if (ok && val.length() == 0 && g_on) { putStr("log_on", ""); g_on = false; g_ring.clear(); }
        reply = ok ? String("log url ") + urlSummary() : String("nvs write failed");
        return true;
    }
    if (sub == "token") {
        if (val == "clear") val = "";
        if (val.length() > 128 || val.indexOf(' ') >= 0) { reply = "token: 1..128 chars, no spaces"; ok = false; return true; }
        ok = putStr("log_token", val);
        if (ok) g_token = val;
        reply = ok ? String(val.length() ? "token set" : "token cleared") : String("nvs write failed");
        return true;
    }
    if (sub == "channels") {
        if (val == "none") val = "";
        if (val.length() > 200) { reply = "list too long"; ok = false; return true; }
        ok = putStr("log_chans", val);
        if (ok) g_chans = val;
        reply = ok ? String("log channels ") + (val.length() ? val : String("none")) : String("nvs write failed");
        return true;
    }
    if (sub == "dms") {
        if (val != "on" && val != "off") { reply = "usage: log dms on|off"; ok = false; return true; }
        ok = putStr("log_dms", val == "on" ? "1" : "");
        if (ok) g_dms = val == "on";
        reply = ok ? String("log dms ") + val : String("nvs write failed");
        return true;
    }
    if (sub == "nodes") {
        if (val != "on" && val != "off") { reply = "usage: log nodes on|off"; ok = false; return true; }
        ok = putStr("log_nodes", val == "on" ? "1" : "");
        if (ok) { g_nodes = val == "on"; g_nodeRate.clear(); }
        reply = ok ? String("log nodes ") + val : String("nvs write failed");
        return true;
    }
    if (sub == "stats") {
        if (val != "on" && val != "off") { reply = "usage: log stats on|off"; ok = false; return true; }
        ok = putStr("log_stats", val == "on" ? "1" : "");
        if (ok) g_stats = val == "on";
        reply = ok ? String("log stats ") + val : String("nvs write failed");
        return true;
    }
    reply = "usage: log [on|off|url|token|channels|dms|nodes|stats]";
    ok = false;
    return true;
}

}  // namespace lanlog
