#include "lan_link.h"

#include "../mesh/spam_filter.h"

#include <ESPmDNS.h>
#include <Preferences.h>
#include <WiFi.h>
#include <WiFiUdp.h>
#include <esp_random.h>

#include <cstring>

#include "../mesh/meshcore.h"
#include "../util/ez_crypto.h"
#include "link_proto.h"
#include "mailbox.h"
#include "mesh_link.h"
#include "mesh_link_proto.h"

namespace lanlink {
namespace {

constexpr const char* kNs = "ezhome";
constexpr size_t kMinSecretLen = 8;
constexpr size_t kMaxPeers = 4;
constexpr uint32_t kHelloIntervalMs = 10 * 1000;
constexpr uint32_t kPeerLiveMs = 30 * 1000;
// Peers that were neither heard from nor seen in mDNS for this long are
// removed from the table.
constexpr uint32_t kPeerForgetMs = 5 * 60 * 1000;
constexpr uint32_t kMdnsIntervalMs = 20 * 1000;
// Transmit delay for LAN-received FLOOD packets. It must outlast a peer's
// own RF repeat (MeshCore rebroadcast delay of 50-200 ms plus roughly
// 0.2-0.7 s airtime at SF8 / BW62.5) so that, when both nodes cover the
// same area, this node hears that repeat and stays quiet.
constexpr uint32_t kLanTxDelayMinMs = 800;
constexpr uint32_t kLanTxDelayMaxMs = 1600;
// Per-peer rate caps in packets/s and burst size. A LoRa channel carries
// at most a few packets per second, so anything above this is a fault or
// abuse and would only burn our airtime.
constexpr uint32_t kRateInPerSec = 3;
constexpr uint32_t kRateInBurst = 15;
constexpr uint32_t kRateOutPerSec = 3;
constexpr uint32_t kRateOutBurst = 15;
// NVS keys of the v1 link (sequence reservation, replay floors). v2 keeps
// sequence and replay state per session in RAM; begin() deletes these.
constexpr const char* kOldKeys[] = {"link_seq", "link_rp"};
// Boot counter carried in HELLO so peers only ever adopt a newer session.
constexpr const char* kBootKey = "link_boot";
// HELLO answers to bootstrap / stale-session frames, all peers together.
constexpr uint32_t kReplyPerSec = 2;
constexpr uint32_t kReplyBurst = 4;

struct Peer {
    bool used = false;
    IPAddress ip;
    uint16_t port = kUdpPort;
    bool idKnown = false;
    uint8_t id[ezlink::kIdLen] = {};
    bool helloSeen = false;
    uint8_t pub[32] = {};
    char name[MAX_NODE_NAME + 1] = {};
    uint32_t lastRx = 0;      // millis of last authenticated frame (0 = never)
    uint32_t lastListed = 0;  // millis of last mDNS sighting
    ezlink::PeerSession session;
    ezlink::TokenBucket inBucket{kRateInPerSec, kRateInBurst};
    ezlink::TokenBucket outBucket{kRateOutPerSec, kRateOutBurst};
    uint32_t rxPackets = 0;
    uint32_t txPackets = 0;
    uint32_t dropped = 0;  // rate-capped, either direction
};

MeshCore* g_mesh = nullptr;
WiFiUDP g_udp;
bool g_started = false;
bool g_haveKey = false;
uint8_t g_key[32];
// Key for mailbox frames over the mesh (mesh_link_proto.h), derived from
// the same secret with another label.
uint8_t g_meshKey[32];
// Test switch `link lanoff on`: behave as if the LAN were down (no frames
// sent, every received frame ignored). RAM only, so a reboot clears it.
bool g_lanOff = false;
uint8_t g_selfId[ezlink::kIdLen];
// This boot's session; generated in start(), once WiFi is up, because the
// hardware RNG is only fully seeded after the radio started.
uint8_t g_session[ezlink::kSessionLen];
uint32_t g_boot = 0;
uint32_t g_seq = 0;  // last sequence number sent in this session
uint32_t g_packetsSent = 0;  // packet frames sent, all peers
uint32_t g_lastHello = 0;
uint32_t g_badFrames = 0;
uint32_t g_replayed = 0;
uint32_t g_rejected = 0;  // wrong receiver, stale or old session
ezlink::TokenBucket g_replyBucket{kReplyPerSec, kReplyBurst};
Peer g_peers[kMaxPeers];

// mDNS results handed from the discovery task to loop().
portMUX_TYPE g_mdnsMux = portMUX_INITIALIZER_UNLOCKED;
struct Found {
    uint32_t ip;
    uint16_t port;
};
Found g_found[kMaxPeers];
size_t g_foundCount = 0;
bool g_foundFresh = false;
TaskHandle_t g_mdnsTask = nullptr;

bool hmac(const uint8_t* key, size_t keyLen, const uint8_t* data, size_t len, uint8_t out[32]) {
    return ezcrypto::hmacSha256(key, keyLen, data, len, out);
}

bool live(const Peer& p, uint32_t now) {
    return p.lastRx != 0 && now - p.lastRx < kPeerLiveMs;
}

void loadKey() {
    Preferences prefs;
    String secret;
    if (prefs.begin(kNs, true)) {
        secret = prefs.getString("link_secret", "");
        prefs.end();
    }
    g_haveKey = secret.length() >= kMinSecretLen &&
                ezlink::deriveKey(hmac, (const uint8_t*)secret.c_str(), secret.length(), g_key) &&
                ezmlink::deriveKey(hmac, (const uint8_t*)secret.c_str(), secret.length(), g_meshKey);
    secret = String();  // drop our copy of the secret
}

// Increments the persisted boot counter once per boot. If NVS fails the
// counter stays as it was, and peers that saw this node before refuse the
// new session until they reboot themselves.
void loadBoot() {
    Preferences prefs;
    if (!prefs.begin(kNs, false)) return;
    g_boot = prefs.getUInt(kBootKey, 0) + 1;
    prefs.putUInt(kBootKey, g_boot);
    for (const char* k : kOldKeys) {
        if (prefs.isKey(k)) prefs.remove(k);
    }
    prefs.end();
}

Peer* findById(const uint8_t* id) {
    for (auto& p : g_peers) {
        if (p.used && p.idKnown && memcmp(p.id, id, ezlink::kIdLen) == 0) return &p;
    }
    return nullptr;
}

Peer* findByAddr(const IPAddress& ip, uint16_t port) {
    for (auto& p : g_peers) {
        if (p.used && p.ip == ip && p.port == port) return &p;
    }
    return nullptr;
}

Peer* addPeer(const IPAddress& ip, uint16_t port) {
    Peer* slot = nullptr;
    uint32_t now = millis();
    for (auto& p : g_peers) {
        if (!p.used) { slot = &p; break; }
    }
    if (!slot) {
        // Reuse the slot of a peer that is no longer live, if any.
        for (auto& p : g_peers) {
            if (!live(p, now)) { slot = &p; break; }
        }
    }
    if (!slot) return nullptr;
    *slot = Peer();
    slot->used = true;
    slot->ip = ip;
    slot->port = port;
    return slot;
}

// Sends one frame to ip:port. receiver / receiverSession null = bootstrap.
void sendRaw(const IPAddress& ip, uint16_t port, uint8_t type, const uint8_t* receiver,
             const uint8_t* receiverSession, const uint8_t* payload, size_t len) {
    if (g_lanOff) return;
    ezlink::Header h{type, g_selfId, receiver, g_session, receiverSession, ++g_seq};
    uint8_t buf[ezlink::kMaxFrame];
    size_t n = ezlink::encode(hmac, g_key, h, payload, len, buf, sizeof(buf));
    if (n == 0) return;
    g_udp.beginPacket(ip, port);
    g_udp.write(buf, n);
    g_udp.endPacket();
}

// Data frames go only to peers whose session we adopted.
void sendFrame(Peer& p, uint8_t type, const uint8_t* payload, size_t len) {
    if (!p.idKnown || !p.session.adopted()) return;
    sendRaw(p.ip, p.port, type, p.id, p.session.session(), payload, len);
}

void sendHelloRaw(const IPAddress& ip, uint16_t port, const uint8_t* receiver,
                  const uint8_t* receiverSession) {
    uint8_t payload[ezlink::kHelloMinLen + MAX_NODE_NAME];
    memcpy(payload, g_mesh->getIdentity().getPublicKey(), 32);
    for (int i = 0; i < 4; i++) payload[32 + i] = (uint8_t)(g_boot >> (8 * i));
    const char* name = g_mesh->getIdentity().getNodeName();
    size_t nl = strnlen(name, MAX_NODE_NAME);
    memcpy(payload + ezlink::kHelloMinLen, name, nl);
    sendRaw(ip, port, ezlink::kTypeHello, receiver, receiverSession, payload,
            ezlink::kHelloMinLen + nl);
}

// Addressed HELLO once the peer's session is known, bootstrap otherwise.
void sendHello(Peer& p) {
    bool addressed = p.idKnown && p.session.adopted();
    sendHelloRaw(p.ip, p.port, addressed ? p.id : nullptr,
                 addressed ? p.session.session() : nullptr);
}

void sendPacketTo(Peer& p, const uint8_t* raw, size_t len, float rssi, float snr, uint8_t flags) {
    if (!p.outBucket.take(millis())) {
        p.dropped++;
        return;
    }
    uint8_t payload[ezlink::kMaxPayload];
    if (ezlink::kPacketMetaLen + len > sizeof(payload)) return;
    int16_t r = (int16_t)rssi;
    payload[0] = (uint8_t)r;
    payload[1] = (uint8_t)((uint16_t)r >> 8);
    payload[2] = (uint8_t)(int8_t)(snr * 4);
    payload[3] = flags;
    memcpy(payload + ezlink::kPacketMetaLen, raw, len);
    sendFrame(p, ezlink::kTypePacket, payload, ezlink::kPacketMetaLen + len);
    p.txPackets++;
    g_packetsSent++;
}

// MeshCore hook: first sighting of a packet over RF.
void onRfHeard(const uint8_t* raw, size_t len, const MeshPacket& pkt, const RxMetadata& meta) {
    if (!g_started || !g_haveKey) return;
    uint32_t now = millis();
    uint8_t rt = pkt.getRouteType();
    if (rt == RouteType::FLOOD || rt == RouteType::TRANSPORT_FLOOD) {
        // Only what a repeater would repeat: RAW_CUSTOM is never re-flooded
        // and a full path can't take another hop.
        if (pkt.getPayloadType() == PayloadType::RAW_CUSTOM) return;
        if (pkt.pathLen + pkt.pathHashSize > MAX_PATH_SIZE) return;
        // Channel messages whose sender matches a spam name rule are not
        // repeated here, so peers need not repeat them either.
        if (spam::instance().nameRuleHit(pkt) >= 0) return;
        for (auto& p : g_peers) {
            if (p.used && live(p, now)) sendPacketTo(p, raw, len, meta.rssi, meta.snr, 0);
        }
        return;
    }
    // DIRECT with an empty path is on its last hop: its destination is
    // whoever hears it. Bridged nodes act as one node, so a peer may be
    // that destination (e.g. a DM reply to the peer's companion app whose
    // return path ended at this node). Peers handle these locally and
    // never repeat them.
    uint8_t hs = pkt.pathHashSize ? pkt.pathHashSize : 1;
    if (pkt.pathLen < hs) {
        for (auto& p : g_peers) {
            if (p.used && live(p, now)) sendPacketTo(p, raw, len, meta.rssi, meta.snr, 0);
        }
        return;
    }
    // Otherwise hand over only when the next hop is a peer's path hash.
    if (memcmp(pkt.path, g_mesh->getIdentity().getPublicKey(), hs) == 0) return;  // ours
    for (auto& p : g_peers) {
        if (p.used && p.helloSeen && live(p, now) && memcmp(pkt.path, p.pub, hs) == 0) {
            sendPacketTo(p, raw, len, meta.rssi, meta.snr, 0);
            return;
        }
    }
}

// MeshCore hook: a packet this node originated.
void onLocalTx(const uint8_t* raw, size_t len) {
    if (!g_started || !g_haveKey) return;
    uint32_t now = millis();
    for (auto& p : g_peers) {
        if (p.used && live(p, now)) sendPacketTo(p, raw, len, 0, 0, ezlink::kPacketFlagLocal);
    }
}

void handleDatagram(const uint8_t* buf, size_t len, const IPAddress& from, uint16_t fromPort) {
    if (g_lanOff) return;
    ezlink::Frame f;
    if (ezlink::decode(hmac, g_key, buf, len, f) != ezlink::Decode::Ok) {
        g_badFrames++;
        return;
    }
    if (memcmp(f.sender, g_selfId, ezlink::kIdLen) == 0) return;  // our own echo

    Peer* p = findById(f.sender);
    if (!p) {
        // An mDNS entry at this address whose id is still unknown; a slot
        // already bound to another id is left alone.
        p = findByAddr(from, fromPort);
        if (p && p->idKnown) p = nullptr;
    }
    if (!p) p = addPeer(from, fromPort);
    if (!p) return;
    if (!p->idKnown) {
        memcpy(p->id, f.sender, ezlink::kIdLen);
        p->idKnown = true;
    }
    uint32_t now = millis();
    ezlink::Accept verdict = p->session.check(f, g_selfId, g_session);
    if (verdict == ezlink::Accept::Bootstrap || verdict == ezlink::Accept::StaleSession) {
        // The sender does not know this boot's session yet. Answer at the
        // address the frame came from, without moving the peer there: the
        // frame may be a recording, and only an adopted HELLO moves a peer.
        if (g_replyBucket.take(now)) sendHelloRaw(from, fromPort, f.sender, f.senderSession);
        return;
    }
    if (verdict == ezlink::Accept::Replay) {
        g_replayed++;
        return;
    }
    if (verdict != ezlink::Accept::Ok) {
        g_rejected++;
        return;
    }
    bool wasLive = live(*p, now);
    // Only a HELLO moves a known peer to a new address, so a frame
    // re-sent from elsewhere cannot redirect our traffic.
    if (f.type == ezlink::kTypeHello) {
        p->ip = from;
        p->port = fromPort;
    }
    p->lastRx = now;

    if (f.type == ezlink::kTypeHello) {
        if (memcmp(f.payload, f.sender, ezlink::kIdLen) != 0) return;
        memcpy(p->pub, f.payload, 32);
        size_t nl = f.payloadLen - ezlink::kHelloMinLen;
        if (nl > MAX_NODE_NAME) nl = MAX_NODE_NAME;
        for (size_t i = 0; i < nl; i++) {
            char c = (char)f.payload[ezlink::kHelloMinLen + i];
            p->name[i] = (c >= 0x20 && c <= 0x7E) ? c : '?';
        }
        p->name[nl] = '\0';
        bool up = !p->helloSeen || !wasLive;
        p->helloSeen = true;
        meshlink::onLanHello(p->pub);
        if (up) {
            Serial.printf("link peer up %s %s\n", p->ip.toString().c_str(), p->name);
            sendHello(*p);  // answer at once so the other side goes live too
            meshlink::onLanPeerUp(p->pub);
        }
        return;
    }
    if (f.type == ezlink::kTypeMboxPut || f.type == ezlink::kTypeMboxDel) {
        if (!p->inBucket.take(now)) {
            p->dropped++;
            return;
        }
        if (f.type == ezlink::kTypeMboxPut) mailbox::onPeerPut(f.payload, f.payloadLen);
        else mailbox::onPeerDel(f.payload, f.payloadLen);
        return;
    }
    if (f.type == ezlink::kTypeMboxIds) {
        if (!p->helloSeen) return;
        if (!p->inBucket.take(now)) {
            p->dropped++;
            return;
        }
        meshlink::onLanIds(p->pub, f.payload, f.payloadLen);
        return;
    }
    if (f.type != ezlink::kTypePacket || f.payloadLen <= ezlink::kPacketMetaLen) return;
    if (!p->inBucket.take(now)) {
        p->dropped++;
        return;
    }
    p->rxPackets++;
    RxMetadata meta;
    meta.rssi = (float)(int16_t)((uint16_t)f.payload[0] | ((uint16_t)f.payload[1] << 8));
    meta.snr = (float)(int8_t)f.payload[2] / 4.0f;
    meta.timestamp = now;
    uint32_t delay = kLanTxDelayMinMs + esp_random() % (kLanTxDelayMaxMs - kLanTxDelayMinMs + 1);
    g_mesh->injectLanPacket(f.payload + ezlink::kPacketMetaLen, f.payloadLen - ezlink::kPacketMetaLen,
                            meta, delay);
}

void mdnsTask(void*) {
    for (;;) {
        int n = MDNS.queryService("ezhome", "tcp");
        Found found[kMaxPeers];
        size_t count = 0;
        uint32_t self = (uint32_t)WiFi.localIP();
        for (int i = 0; i < n && count < kMaxPeers; i++) {
            uint32_t ip = (uint32_t)MDNS.address(i);
            if (ip == 0 || ip == self) continue;
            found[count].ip = ip;
            found[count].port = MDNS.port(i);
            count++;
        }
        portENTER_CRITICAL(&g_mdnsMux);
        memcpy(g_found, found, sizeof(found));
        g_foundCount = count;
        g_foundFresh = true;
        portEXIT_CRITICAL(&g_mdnsMux);
        vTaskDelay(pdMS_TO_TICKS(kMdnsIntervalMs));
    }
}

void mergeMdns() {
    Found found[kMaxPeers];
    size_t count;
    portENTER_CRITICAL(&g_mdnsMux);
    if (!g_foundFresh) {
        portEXIT_CRITICAL(&g_mdnsMux);
        return;
    }
    memcpy(found, g_found, sizeof(found));
    count = g_foundCount;
    g_foundFresh = false;
    portEXIT_CRITICAL(&g_mdnsMux);

    uint32_t now = millis();
    for (size_t i = 0; i < count; i++) {
        IPAddress ip(found[i].ip);
        Peer* p = findByAddr(ip, found[i].port);
        if (!p) {
            p = addPeer(ip, found[i].port);
            if (!p) continue;
            Serial.printf("link found %s:%u via mDNS\n", ip.toString().c_str(), found[i].port);
            sendHello(*p);
        }
        p->lastListed = now;
    }
}

void start() {
    if (g_started) return;
    esp_fill_random(g_session, sizeof(g_session));
    g_seq = 0;
    g_udp.begin(kUdpPort);
    char host[24];
    char shortId[8];
    g_mesh->getIdentity().getShortId(shortId);
    snprintf(host, sizeof(host), "ezhome-%s", shortId);
    if (MDNS.begin(host)) {
        MDNS.addService("ezhome", "tcp", kUdpPort);
        MDNS.addServiceTxt("ezhome", "tcp", "transport", "udp");
        MDNS.addServiceTxt("ezhome", "tcp", "v", "2");
        if (!g_mdnsTask) {
            xTaskCreatePinnedToCore(mdnsTask, "ezhome_mdns", 4096, nullptr, 1, &g_mdnsTask, 0);
        }
    } else {
        Serial.println("link mDNS failed; peers can still find this node");
    }
    g_started = true;
    Serial.printf("link listening udp=%u host=%s.local\n", (unsigned)kUdpPort, host);
}

}  // namespace

void begin(MeshCore* mesh) {
    g_mesh = mesh;
    memcpy(g_selfId, mesh->getIdentity().getPublicKey(), ezlink::kIdLen);
    loadKey();
    loadBoot();
    mesh->setRfHeardHook(onRfHeard);
    mesh->setLocalTxHook(onLocalTx);
    Serial.printf("link %s\n", g_haveKey ? "secret set" : "off (use: link <secret>)");
}

void loop() {
    if (!g_mesh || !g_haveKey || WiFi.status() != WL_CONNECTED) return;
    start();
    mergeMdns();

    uint8_t buf[ezlink::kMaxFrame + 1];
    for (int budget = 8; budget > 0; budget--) {
        int size = g_udp.parsePacket();
        if (size <= 0) break;
        IPAddress from = g_udp.remoteIP();
        uint16_t port = g_udp.remotePort();
        int n = g_udp.read(buf, sizeof(buf));
        if (n <= 0 || n != size) {
            g_badFrames++;  // oversized or truncated
            continue;
        }
        handleDatagram(buf, (size_t)n, from, port);
    }

    uint32_t now = millis();
    if (now - g_lastHello >= kHelloIntervalMs) {
        g_lastHello = now;
        for (auto& p : g_peers) {
            if (!p.used) continue;
            bool heard = p.lastRx != 0 && now - p.lastRx < kPeerForgetMs;
            bool listed = p.lastListed != 0 && now - p.lastListed < kPeerForgetMs;
            if (!heard && !listed && (p.lastRx != 0 || p.lastListed != 0)) {
                p.used = false;
                continue;
            }
            sendHello(p);
        }
    }
}

bool setSecret(const String& secret) {
    if (secret.length() > 0 && secret.length() < kMinSecretLen) return false;
    Preferences prefs;
    if (!prefs.begin(kNs, false)) return false;
    bool ok = secret.length() == 0 ? (prefs.remove("link_secret") || !prefs.isKey("link_secret"))
                                   : prefs.putString("link_secret", secret) == secret.length();
    prefs.end();
    if (!ok) return false;
    loadKey();
    // Peers keyed under the old secret can't talk to us any more; start
    // their sessions afresh under the new key.
    for (auto& p : g_peers) {
        p.session.reset();
        p.lastRx = 0;
        p.helloSeen = false;
    }
    g_lastHello = 0;
    return true;
}

void shareMailbox(uint8_t type, const uint8_t* payload, size_t len) {
    if (!g_started || !g_haveKey) return;
    uint32_t now = millis();
    for (auto& p : g_peers) {
        if (p.used && live(p, now)) sendFrame(p, type, payload, len);
    }
}

bool sendToPeer(const uint8_t pub[32], uint8_t type, const uint8_t* payload, size_t len) {
    if (!g_started || !g_haveKey || g_lanOff) return false;
    uint32_t now = millis();
    for (auto& p : g_peers) {
        if (p.used && p.helloSeen && live(p, now) && memcmp(p.pub, pub, 32) == 0) {
            if (!p.idKnown || !p.session.adopted()) return false;
            sendFrame(p, type, payload, len);
            return true;
        }
    }
    return false;
}

bool peerInfo(const uint8_t pub[32], PeerInfo& out) {
    uint32_t now = millis();
    for (const auto& p : g_peers) {
        if (p.used && p.helloSeen && memcmp(p.pub, pub, 32) == 0) {
            out.lastRx = p.lastRx;
            out.lastListed = p.lastListed;
            out.live = live(p, now) && !g_lanOff;
            out.name = p.name;
            return true;
        }
    }
    return false;
}

bool usable() { return g_haveKey && !g_lanOff && WiFi.status() == WL_CONNECTED; }

void setLanOff(bool on) {
    g_lanOff = on;
    if (!on) g_lastHello = 0;  // say hello at once so peers go live again
}

bool lanOff() { return g_lanOff; }

uint32_t bootCounter() { return g_boot; }

bool meshKey(uint8_t out[32]) {
    if (!g_haveKey) return false;
    memcpy(out, g_meshKey, 32);
    return true;
}

bool enabled() { return g_haveKey; }

size_t livePeers() {
    uint32_t now = millis();
    size_t n = 0;
    for (const auto& p : g_peers) n += (p.used && live(p, now)) ? 1 : 0;
    return n;
}

String summary() {
    if (!g_haveKey) return "off";
    return String((unsigned)livePeers());
}

void printDetails() {
    if (!g_haveKey) {
        Serial.println("link off");
        return;
    }
    Serial.printf("link udp=%u started=%s live=%u bad=%lu replay=%lu rejected=%lu lan_rx=%lu suppressed=%lu expired=%lu\n",
                  (unsigned)kUdpPort, g_started ? "yes" : "no", (unsigned)livePeers(),
                  (unsigned long)g_badFrames, (unsigned long)g_replayed, (unsigned long)g_rejected,
                  (unsigned long)g_mesh->getLanRxCount(),
                  (unsigned long)g_mesh->getLanSuppressedCount(),
                  (unsigned long)g_mesh->getLanExpiredCount());
    uint32_t now = millis();
    for (const auto& p : g_peers) {
        if (!p.used) continue;
        long age = p.lastRx ? (long)((now - p.lastRx) / 1000) : -1;
        Serial.printf("  peer %s:%u name=%s hash=%02X live=%s last=%lds rx=%lu tx=%lu capped=%lu\n",
                      p.ip.toString().c_str(), (unsigned)p.port, p.helloSeen ? p.name : "?",
                      p.helloSeen ? p.pub[0] : 0, live(p, now) ? "yes" : "no", age,
                      (unsigned long)p.rxPackets, (unsigned long)p.txPackets,
                      (unsigned long)p.dropped);
    }
}

uint32_t packetsSent() { return g_packetsSent; }

}  // namespace lanlink
