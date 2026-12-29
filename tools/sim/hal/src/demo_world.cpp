// Demo world for the simulator (see sim_demo.h).
//
// Twelve fictional nodes around Greenwich Park, London (a public landmark,
// chosen so no real user's area is implied). Their Ed25519 keys come from
// SHA-256("ezos-demo-node-<n>"), so the same nodes appear on every run and
// nothing is secret. Frames are real MeshCore frames built here and handed
// to the firmware through the simulated radio, so they take the normal
// receive path (signature checks, decryption, mesh/node_discovered,
// packet sniffer, radio monitor).
#include "sim_demo.h"

#include <Arduino.h>
#include <Curve25519.h>
#include <Ed25519.h>

#include <cmath>
#include <cstdio>
#include <cstring>
#include <ctime>
#include <deque>
#include <string>
#include <vector>

#include "lua/lua_bindings.h"
#include "lua/lua_runtime.h"
#include "mesh/identity.h"
#include "mesh/meshcore.h"
#include "mesh/packet.h"
#include "sim_config.h"
#include "sim_radio_link.h"
#include "util/ez_crypto.h"

extern MeshCore* mesh;

namespace sim {
namespace demo {
namespace {

constexpr double kCenterLat = 51.4769;   // Greenwich Park
constexpr double kCenterLon = -0.0005;
constexpr const char* kChannel = "#demo";

struct Node {
    const char* name;
    uint8_t role;        // 0x01 chat, 0x02 repeater
    double dLat, dLon;   // offset from the centre, degrees
    int baseRssi;        // typical RSSI at the device, dBm
    uint8_t seed[32];
    uint8_t priv[64];    // [seed][public], the layout Identity uses
    uint8_t pub[32];
};

Node g_nodes[] = {
    {"Kestrel", 0x01, 0.0021, -0.0034, -78},
    {"Juniper", 0x01, -0.0012, 0.0019, -84},
    {"Harbor RPT", 0x02, 0.0063, 0.0041, -92},
    {"Lantern", 0x01, -0.0049, -0.0062, -101},
    {"Otter", 0x01, 0.0035, 0.0078, -97},
    {"Maple RPT", 0x02, -0.0081, 0.0015, -105},
    {"Quill", 0x01, 0.0094, -0.0021, -109},
    {"Birch", 0x01, -0.0027, -0.0105, -112},
    {"Nimbus", 0x01, 0.0118, 0.0092, -114},
    {"Pebble", 0x01, -0.0101, -0.0083, -110},
    {"Saffron", 0x01, 0.0052, -0.0127, -106},
    {"Tide RPT", 0x02, -0.0139, 0.0109, -116},
};
constexpr int kNodeCount = sizeof(g_nodes) / sizeof(g_nodes[0]);
constexpr int kContact = 1;  // Juniper answers DMs

const char* const kChannelLines[] = {
    "Morning all, anyone near the observatory?",
    "Repeater on the hill is back up.",
    "Signal check from the east gate.",
    "Coffee at the bandstand at 11?",
    "Testing a new antenna, how is my RSSI?",
    "Clear skies, great range today.",
    "Walking the north loop, will relay.",
    "Battery at 60 percent, still going.",
};
const char* const kDmReplies[] = {
    "Got it, thanks!",
    "Copy that. All quiet here.",
    "I am a demo node in the simulator - nobody is really here.",
    "Heading to the park now, see you there.",
};
const char* const kPokeLines[] = {
    "Hi! This is Juniper, a demo contact. Try replying.",
    "Ping from the demo world.",
    "Are you on #demo too?",
};

bool g_enabled = false;
bool g_paused = false;
bool g_busy = false;
int g_speed = 1;
uint64_t g_demoMs = 0;     // demo clock: real time x speed, stops while paused
uint32_t g_lastReal = 0;
uint32_t g_rng = 0x9E3779B9u;
uint32_t g_lastWireTs = 0;
bool g_channelJoined = false;
uint32_t g_delivered[16] = {};
int g_replyIdx = 0, g_pokeIdx = 0, g_lineIdx = 0, g_advertIdx = 0;

uint8_t g_chanKey[16], g_chanSecret[32], g_chanHash;

struct Pending {
    uint64_t at;
    std::vector<uint8_t> frame;
    float rssi, snr;
};
std::deque<Pending> g_pending;   // ordered by `at`, demo clock
std::deque<RadioFrame> g_rx;     // ready for the radio

std::string g_nmea;  // Serial1 bytes not yet read
size_t g_nmeaPos = 0;
uint32_t g_nmeaAt = 0;

uint64_t nextAdvert = 0, nextChannel = 20000, nextNoise = 3000, nextPoke = 45000;

uint32_t rnd() {
    g_rng ^= g_rng << 13;
    g_rng ^= g_rng >> 17;
    g_rng ^= g_rng << 5;
    return g_rng;
}
int rndRange(int lo, int hi) { return lo + int(rnd() % uint32_t(hi - lo + 1)); }

void put32(std::vector<uint8_t>& v, uint32_t x) {
    for (int i = 0; i < 4; i++) v.push_back(uint8_t(x >> (8 * i)));
}

uint32_t wireTime() {
    uint32_t t = uint32_t(time(nullptr));
    if (t <= g_lastWireTs) t = g_lastWireTs + 1;
    g_lastWireTs = t;
    return t;
}

const uint8_t* devicePub() { return mesh ? mesh->getIdentity().getPublicKey() : nullptr; }

void deriveNode(Node& n, int i, int salt) {
    char label[48];
    snprintf(label, sizeof label, "ezos-demo-node-%d-%d", i, salt);
    ezcrypto::sha256((const uint8_t*)label, strlen(label), n.seed);
    Ed25519::derivePublicKey(n.pub, n.seed);
    memcpy(n.priv, n.seed, 32);
    memcpy(n.priv + 32, n.pub, 32);
}

// Every node needs a distinct 1-byte path hash, also distinct from the
// device's, or the firmware could not tell their DMs apart.
void deriveAll(uint8_t avoid) {
    for (int i = 0; i < kNodeCount; i++) {
        for (int salt = 0;; salt++) {
            deriveNode(g_nodes[i], i, salt);
            bool clash = g_nodes[i].pub[0] == avoid || g_nodes[i].pub[0] == 0x00 || g_nodes[i].pub[0] == 0xFF;
            for (int j = 0; j < i && !clash; j++) clash = g_nodes[j].pub[0] == g_nodes[i].pub[0];
            if (!clash) break;
        }
    }
}

// A plausible flood path: up to three repeater hashes.
void randomPath(MeshPacket& p, int maxHops) {
    p.pathHashSize = 1;
    p.pathLen = 0;
    int hops = maxHops > 0 ? rndRange(0, maxHops) : 0;
    for (int h = 0; h < hops; h++) {
        static const int reps[] = {2, 5, 11};
        p.path[p.pathLen++] = g_nodes[reps[rnd() % 3]].pub[0];
    }
}

void queueFrame(uint64_t at, const MeshPacket& p, const Node& from) {
    uint8_t buf[MeshPacket::MAX_SIZE];
    size_t n = p.serialize(buf, sizeof buf);
    if (!n) return;
    int hops = p.pathHashSize ? p.pathLen / p.pathHashSize : 0;
    float rssi = float(from.baseRssi + rndRange(-4, 4) + (g_busy ? rndRange(-3, 0) : 0));
    if (hops) rssi = float(rndRange(-104, -82));  // heard from the last repeater
    float snr = (rssi + 118.0f) / 3.0f + float(rndRange(-15, 15)) / 10.0f;
    if (snr > 12) snr = 12;
    if (snr < -12) snr = -12;
    Pending pend{at, std::vector<uint8_t>(buf, buf + n), rssi, snr};
    auto it = g_pending.begin();
    while (it != g_pending.end() && it->at <= at) ++it;
    g_pending.insert(it, std::move(pend));
}

MeshPacket newPacket(uint8_t route, uint8_t type) {
    MeshPacket p;
    p.clear();
    p.header = makeHeader(route, type);
    p.pathHashSize = 1;
    return p;
}

void sendAdvert(int i, uint64_t at) {
    Node& n = g_nodes[i];
    MeshPacket p = newPacket(RouteType::FLOOD, PayloadType::ADVERT);
    randomPath(p, n.role == 0x02 ? 1 : 3);
    std::vector<uint8_t> app;
    app.push_back(uint8_t(n.role | 0x10 | 0x80));
    put32(app, uint32_t(int32_t(lround((kCenterLat + n.dLat) * 1e6))));
    put32(app, uint32_t(int32_t(lround((kCenterLon + n.dLon) * 1e6))));
    app.insert(app.end(), n.name, n.name + strlen(n.name));

    uint32_t ts = wireTime();
    std::vector<uint8_t> msg(n.pub, n.pub + 32);
    put32(msg, ts);
    msg.insert(msg.end(), app.begin(), app.end());
    uint8_t sig[64];
    Ed25519::sign(sig, n.seed, n.pub, msg.data(), msg.size());

    size_t len = 0;
    memcpy(p.payload, n.pub, 32), len = 32;
    memcpy(p.payload + len, msg.data() + 32, 4), len += 4;
    memcpy(p.payload + len, sig, 64), len += 64;
    memcpy(p.payload + len, app.data(), app.size()), len += app.size();
    p.payloadLen = uint16_t(len);
    queueFrame(at, p, n);
}

// AES-128-ECB with zero padding, then a 2-byte HMAC over the ciphertext:
// the MeshCore encrypt-then-MAC used by channels and DMs.
size_t sealInto(const uint8_t* aesKey, const uint8_t* macKey, size_t macKeyLen,
                const std::vector<uint8_t>& plain, uint8_t* out) {
    std::vector<uint8_t> padded(plain);
    while (padded.size() % 16) padded.push_back(0);
    ezcrypto::aes128EcbEncrypt(aesKey, padded.data(), out + 2, padded.size());
    uint8_t mac[32];
    ezcrypto::hmacSha256(macKey, macKeyLen, out + 2, padded.size(), mac);
    out[0] = mac[0];
    out[1] = mac[1];
    return padded.size() + 2;
}

void sendChannel(int i, const char* text, uint64_t at) {
    std::vector<uint8_t> plain;
    put32(plain, wireTime());
    plain.push_back(0);
    std::string content = std::string(g_nodes[i].name) + ": " + text;
    plain.insert(plain.end(), content.begin(), content.end());
    MeshPacket p = newPacket(RouteType::FLOOD, PayloadType::GRP_TXT);
    randomPath(p, 2);
    p.payload[0] = g_chanHash;
    p.payloadLen = uint16_t(1 + sealInto(g_chanKey, g_chanSecret, 32, plain, p.payload + 1));
    queueFrame(at, p, g_nodes[i]);
}

bool sharedSecret(const Node& n, const uint8_t* otherPub, uint8_t out[32]) {
    uint8_t h[64], x[32], other[32];
    ezcrypto::sha512(n.seed, 32, h);
    memcpy(x, h, 32);
    x[0] &= 0xF8;
    x[31] &= 0x7F;
    x[31] |= 0x40;
    if (!Identity::ed25519PubKeyToX25519(otherPub, other)) return false;
    return Curve25519::eval(out, x, other);
}

void sendDm(int i, const char* text, uint64_t at) {
    const uint8_t* dev = devicePub();
    uint8_t secret[32];
    if (!dev || !sharedSecret(g_nodes[i], dev, secret)) return;
    std::vector<uint8_t> plain;
    put32(plain, wireTime());
    plain.push_back(0);
    plain.insert(plain.end(), text, text + strlen(text));
    MeshPacket p = newPacket(RouteType::FLOOD, PayloadType::TXT_MSG);
    randomPath(p, 1);
    p.payload[0] = dev[0];
    p.payload[1] = g_nodes[i].pub[0];
    p.payloadLen = uint16_t(2 + sealInto(secret, secret, 32, plain, p.payload + 2));
    queueFrame(at, p, g_nodes[i]);
}

// Traffic the device only overhears: other nodes' requests, paths, ACKs.
void sendBackground(uint64_t at) {
    int a = rndRange(0, kNodeCount - 1), b = rndRange(0, kNodeCount - 1);
    if (a == b) b = (b + 1) % kNodeCount;
    static const uint8_t types[] = {PayloadType::ACK, PayloadType::PATH, PayloadType::ANON_REQ,
                                    PayloadType::REQ, PayloadType::RESPONSE, PayloadType::TXT_MSG,
                                    PayloadType::TRACE, PayloadType::GRP_DATA};
    uint8_t type = types[rnd() % sizeof types];
    bool direct = type == PayloadType::RESPONSE || type == PayloadType::TRACE || (rnd() & 1);
    MeshPacket p = newPacket(direct ? RouteType::DIRECT : RouteType::FLOOD, type);
    if (direct) {
        p.pathLen = 0;  // last hop: addressed past us
    } else {
        randomPath(p, 3);
    }
    size_t len = 0;
    auto fill = [&](size_t n) { for (size_t k = 0; k < n; k++) p.payload[len++] = uint8_t(rnd()); };
    switch (type) {
        case PayloadType::ACK: fill(4); break;
        case PayloadType::ANON_REQ:
            p.payload[len++] = g_nodes[b].pub[0];
            memcpy(p.payload + len, g_nodes[a].pub, 32), len += 32;
            fill(2 + 16 * rndRange(1, 2));
            break;
        case PayloadType::GRP_DATA:
            p.payload[len++] = uint8_t(rnd());
            fill(2 + 16 * rndRange(1, 3));
            break;
        case PayloadType::TRACE: fill(9); break;
        default:
            p.payload[len++] = g_nodes[b].pub[0];
            p.payload[len++] = g_nodes[a].pub[0];
            fill(2 + 16 * rndRange(1, 3));
    }
    p.payloadLen = uint16_t(len);
    queueFrame(at, p, g_nodes[a]);
}

// The device transmitted: answer DMs to the demo contact and channel
// messages on #demo.
void onDeviceTx(const uint8_t* data, size_t len) {
    MeshPacket p;
    if (!p.deserialize(data, len)) return;
    const uint8_t* dev = devicePub();
    if (!dev) return;
    Node& c = g_nodes[kContact];
    if (p.getPayloadType() == PayloadType::TXT_MSG && p.payloadLen >= 4 + 16 &&
        p.payload[0] == c.pub[0] && p.payload[1] == dev[0]) {
        uint8_t secret[32];
        if (!sharedSecret(c, dev, secret)) return;
        size_t ctLen = p.payloadLen - 4;
        if (ctLen % 16) return;
        std::vector<uint8_t> plain(ctLen);
        ezcrypto::aes128EcbDecrypt(secret, p.payload + 4, plain.data(), ctLen);
        size_t textEnd = 5;
        while (textEnd < plain.size() && plain[textEnd]) textEnd++;
        if ((plain[4] >> 2) != 0) return;  // not plain text (e.g. a CLI command)
        // ACK = first 4 bytes of SHA-256(inner plaintext || sender pubkey).
        std::vector<uint8_t> h(plain.begin(), plain.begin() + textEnd);
        h.insert(h.end(), dev, dev + 32);
        uint8_t digest[32];
        ezcrypto::sha256(h.data(), h.size(), digest);
        MeshPacket ack = newPacket(RouteType::FLOOD, PayloadType::ACK);
        randomPath(ack, 1);
        memcpy(ack.payload, digest, 4);
        ack.payloadLen = 4;
        queueFrame(g_demoMs + 1200, ack, c);
        sendDm(kContact, kDmReplies[g_replyIdx++ % 4], g_demoMs + 4500);
    } else if (p.getPayloadType() == PayloadType::GRP_TXT && p.payloadLen > 0 && p.payload[0] == g_chanHash) {
        sendChannel(0, "Heard you loud and clear on #demo.", g_demoMs + 3500);
    }
}

class DemoLink : public RadioLink {
public:
    void transmit(const uint8_t* data, size_t len, const RadioParams&) override {
        if (g_enabled) onDeviceTx(data, len);
    }
    bool receive(const RadioParams&, RadioFrame& out) override {
        if (g_rx.empty()) return false;
        out = std::move(g_rx.front());
        g_rx.pop_front();
        return true;
    }
    const char* name() const override { return "demo"; }
};
DemoLink g_link;

// NMEA checksum: XOR of the bytes between '$' and '*'.
void emitSentence(const std::string& body) {
    uint8_t cs = 0;
    for (char ch : body) cs ^= uint8_t(ch);
    char tail[8];
    snprintf(tail, sizeof tail, "*%02X\r\n", cs);
    g_nmea += "$" + body + tail;
}

void fmtCoord(char* out, size_t n, double deg, bool lat) {
    double a = fabs(deg);
    int d = int(a);
    double m = (a - d) * 60.0;
    if (lat) snprintf(out, n, "%02d%07.4f,%c", d, m, deg >= 0 ? 'N' : 'S');
    else snprintf(out, n, "%03d%07.4f,%c", d, m, deg >= 0 ? 'E' : 'W');
}

// One fix a second, walking a 20-minute loop (demo clock) around the park.
void pumpGps() {
    if (millis() - g_nmeaAt < 1000) return;
    g_nmeaAt = millis();
    if (g_nmeaPos > 4096) {
        g_nmea.erase(0, g_nmeaPos);
        g_nmeaPos = 0;
    }
    double phase = double(g_demoMs % 1200000) / 1200000.0 * 2 * M_PI;
    double lat = kCenterLat + 0.0025 * sin(phase);
    double lon = kCenterLon + 0.0040 * cos(phase);
    double course = fmod(360.0 + atan2(0.0040 * -sin(phase), 0.0025 * cos(phase)) * 180.0 / M_PI, 360.0);
    time_t now = time(nullptr);
    struct tm t;
    gmtime_r(&now, &t);
    char la[24], lo[24], hms[16], dmy[8], body[160];
    fmtCoord(la, sizeof la, lat, true);
    fmtCoord(lo, sizeof lo, lon, false);
    snprintf(hms, sizeof hms, "%02d%02d%02d.00", t.tm_hour, t.tm_min, t.tm_sec);
    snprintf(dmy, sizeof dmy, "%02d%02d%02d", t.tm_mday, t.tm_mon + 1, t.tm_year % 100);
    snprintf(body, sizeof body, "GPGGA,%s,%s,%s,1,09,0.9,42.0,M,45.0,M,,", hms, la, lo);
    emitSentence(body);
    snprintf(body, sizeof body, "GPRMC,%s,A,%s,%s,%.1f,%.1f,%s,,,A", hms, la, lo, g_paused ? 0.0 : 2.6 * g_speed,
             course, dmy);
    emitSentence(body);
}

void joinChannel() {
    if (g_channelJoined || !LuaRuntime::instance().getState()) return;
    // Hashtag channel: the key is derived from the name itself.
    g_channelJoined = LuaRuntime::instance().executeString(
        "local ch = require('services.channels')\n"
        "if ch.join and not (ch.is_joined and ch.is_joined('#demo')) then ch.join('#demo', '#demo') end",
        "demo");
}

// Make the bundled Greenwich map (tools/sim/data/sd/maps) the Map screen's
// default, unless the user already picked another one, and start it at
// zoom 13 on the park (where the nodes and the GPS loop are) instead of
// the whole archive at zoom 12. Retried about once a second for the first
// minute, because the SD card may not be mounted yet on the first try;
// the Lua sets _G.__demo_map_seeded once it has decided either way.
void seedMap() {
    static bool done = false;
    static uint32_t nextTry = 0;
    static int tries = 0;
    lua_State* L = LuaRuntime::instance().getState();
    if (done || !L || millis() < nextTry) return;
    nextTry = millis() + 1000;
    LuaRuntime::instance().executeString(
        "local mp = require('util.map_prefs')\n"
        "local gw = '/sd/maps/greenwich.tdmap'\n"
        "if ez.storage.get_pref(mp.DEFAULT_KEY, '') ~= '' then _G.__demo_map_seeded = true return end\n"
        "if (ez.storage.file_size(gw) or 0) <= 0 then return end\n"
        "ez.storage.set_pref(mp.DEFAULT_KEY, gw)\n"
        "if not mp.get_view(gw) then mp.set_view(gw, '51.4769,-0.0005,13') end\n"
        "print('[demo] default map: ' .. gw)\n"
        "_G.__demo_map_seeded = true",
        "demo");
    lua_getglobal(L, "__demo_map_seeded");
    done = lua_toboolean(L, -1) || ++tries >= 60;
    lua_pop(L, 1);
}

}  // namespace

void enable() {
    g_enabled = true;
    uint8_t h[32];
    ezcrypto::sha256((const uint8_t*)kChannel, strlen(kChannel), h);
    memcpy(g_chanKey, h, 16);
    memset(g_chanSecret, 0, sizeof g_chanSecret);
    memcpy(g_chanSecret, g_chanKey, 16);
    ezcrypto::sha256(g_chanKey, 16, h);
    g_chanHash = h[0];
    deriveAll(0x00);
    setRadioLink(&g_link);
}

bool enabled() { return g_enabled; }

void tick() {
    if (!g_enabled) return;
    uint32_t real = millis();
    uint32_t step = g_lastReal ? real - g_lastReal : 0;
    g_lastReal = real;
    if (!g_paused) g_demoMs += uint64_t(step) * g_speed;
    pumpGps();
    if (!mesh || !devicePub()) return;

    static bool derived = false;
    if (!derived) {
        deriveAll(devicePub()[0]);  // re-roll any node sharing the device's hash
        derived = true;
        Serial.println("[demo] demo world running: 12 nodes, #demo channel, GPS, battery");
    }
    if (g_demoMs > 2500) joinChannel();
    seedMap();

    if (!g_paused) {
        if (g_demoMs >= nextAdvert) {
            sendAdvert(g_advertIdx % kNodeCount, g_demoMs);
            // First round fast so the node list fills in seconds.
            bool firstRound = g_advertIdx < kNodeCount;
            g_advertIdx++;
            nextAdvert = g_demoMs + (firstRound ? 600 : uint64_t(rndRange(6000, 12000) / (g_busy ? 3 : 1)));
        }
        if (g_demoMs >= nextChannel && g_channelJoined) {
            int who = rndRange(0, kNodeCount - 1);
            sendChannel(who, kChannelLines[g_lineIdx++ % 8], g_demoMs);
            nextChannel = g_demoMs + uint64_t(rndRange(25000, 45000) / (g_busy ? 3 : 1));
        }
        if (g_demoMs >= nextNoise) {
            sendBackground(g_demoMs);
            nextNoise = g_demoMs + uint64_t(rndRange(2500, 6000) / (g_busy ? 4 : 1));
        }
        if (g_demoMs >= nextPoke) {
            pokeDm();
            nextPoke = UINT64_MAX;  // one unprompted DM per session
        }
    }
    while (!g_pending.empty() && g_pending.front().at <= g_demoMs) {
        Pending& p = g_pending.front();
        MeshPacket probe;
        if (probe.deserialize(p.frame.data(), p.frame.size())) g_delivered[probe.getPayloadType() & 0x0F]++;
        RadioFrame f;
        f.data = std::move(p.frame);
        f.rssi = p.rssi;
        f.snr = p.snr;
        g_rx.push_back(std::move(f));
        g_pending.pop_front();
    }
}

void setPaused(bool p) { g_paused = p; }
bool paused() { return g_paused; }
void setSpeed(int f) { g_speed = f < 1 ? 1 : (f > 20 ? 20 : f); }
void setBusy(bool b) { g_busy = b; }
void pokeDm() { if (g_enabled) sendDm(kContact, kPokeLines[g_pokeIdx++ % 3], g_demoMs + 300); }

int batteryRaw() {
    // Triangle wave over 40 demo minutes: 95 % down to 35 % and back.
    double t = double(g_demoMs % 2400000) / 2400000.0;
    double pct = t < 0.5 ? 95 - 120 * t : 35 + 120 * (t - 0.5);
    return 1650 + int(pct * 5);
}

float noiseDbm() {
    return (g_busy ? -104.0f : -117.0f) + float(rndRange(-20, 20)) / 10.0f;
}

int uartAvailable(int port) {
    if (!g_enabled || port != 1) return 0;
    return int(g_nmea.size() - g_nmeaPos);
}

int uartRead(int port) {
    if (!g_enabled || port != 1 || g_nmeaPos >= g_nmea.size()) return -1;
    return uint8_t(g_nmea[g_nmeaPos++]);
}

uint32_t delivered(uint8_t type) { return g_delivered[type & 0x0F]; }

}  // namespace demo
}  // namespace sim
