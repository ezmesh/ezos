#include "lan_link.h"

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
// Sequence numbers are reserved in NVS in blocks so a reboot never reuses
// one: the next boot starts after the last reserved block.
constexpr uint32_t kSeqBlock = 1024;
// Highest sequence number accepted per peer id is saved this often (when it
// changed) and restored at boot as a replay floor.
constexpr uint32_t kReplaySaveMs = 30 * 1000;
constexpr const char* kReplayKey = "link_rp";
constexpr size_t kReplayRec = ezlink::kIdLen + 4;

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
    ezlink::ReplayWindow replay;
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
uint8_t g_selfId[ezlink::kIdLen];
uint32_t g_seq = 0;
uint32_t g_seqReservedUntil = 0;
uint32_t g_lastHello = 0;
uint32_t g_badFrames = 0;
uint32_t g_replayed = 0;
Peer g_peers[kMaxPeers];

// Replay floors restored from NVS, by sender id: [id:8][seq:4 LE] x n.
uint8_t g_floors[kMaxPeers * kReplayRec];
size_t g_floorCount = 0;
bool g_replayDirty = false;
uint32_t g_replaySavedAt = 0;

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
                ezlink::deriveKey(hmac, (const uint8_t*)secret.c_str(), secret.length(), g_key);
    secret = String();  // drop our copy of the secret
}

uint32_t nextSeq() {
    if (g_seq >= g_seqReservedUntil) {
        Preferences prefs;
        if (prefs.begin(kNs, false)) {
            g_seqReservedUntil = g_seq + kSeqBlock;
            prefs.putUInt("link_seq", g_seqReservedUntil);
            prefs.end();
        }
    }
    return g_seq++;
}

void loadSeq() {
    Preferences prefs;
    if (prefs.begin(kNs, true)) {
        g_seq = prefs.getUInt("link_seq", 0);
        prefs.end();
    }
    g_seqReservedUntil = g_seq;  // first nextSeq() reserves a fresh block
}

void loadReplayFloors() {
    Preferences prefs;
    if (!prefs.begin(kNs, true)) return;
    size_t n = prefs.getBytesLength(kReplayKey);
    if (n > 0 && n <= sizeof(g_floors) && n % kReplayRec == 0) {
        prefs.getBytes(kReplayKey, g_floors, n);
        g_floorCount = n / kReplayRec;
    }
    prefs.end();
}

// Applies a restored floor to a peer seen for the first time since boot.
void applyFloor(Peer& p) {
    for (size_t i = 0; i < g_floorCount; i++) {
        const uint8_t* r = g_floors + i * kReplayRec;
        if (memcmp(r, p.id, ezlink::kIdLen) != 0) continue;
        uint32_t seq = (uint32_t)r[8] | ((uint32_t)r[9] << 8) | ((uint32_t)r[10] << 16) |
                       ((uint32_t)r[11] << 24);
        p.replay.setFloor(seq);
        return;
    }
}

void saveReplayFloors() {
    // Merge: live peers' highest seq, plus restored floors of peers not
    // heard since boot.
    uint8_t out[kMaxPeers * kReplayRec];
    size_t n = 0;
    for (const auto& p : g_peers) {
        if (!p.used || !p.idKnown || !p.replay.started() || n >= kMaxPeers) continue;
        uint8_t* r = out + n * kReplayRec;
        memcpy(r, p.id, ezlink::kIdLen);
        uint32_t seq = p.replay.highest();
        for (int i = 0; i < 4; i++) r[8 + i] = (uint8_t)(seq >> (8 * i));
        n++;
    }
    for (size_t i = 0; i < g_floorCount && n < kMaxPeers; i++) {
        const uint8_t* f = g_floors + i * kReplayRec;
        bool dup = false;
        for (size_t j = 0; j < n; j++) dup |= memcmp(out + j * kReplayRec, f, ezlink::kIdLen) == 0;
        if (!dup) memcpy(out + (n++) * kReplayRec, f, kReplayRec);
    }
    Preferences prefs;
    if (!prefs.begin(kNs, false)) return;
    prefs.putBytes(kReplayKey, out, n * kReplayRec);
    prefs.end();
    memcpy(g_floors, out, n * kReplayRec);
    g_floorCount = n;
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

void sendFrame(Peer& p, uint8_t type, const uint8_t* payload, size_t len) {
    uint8_t buf[ezlink::kMaxFrame];
    size_t n = ezlink::encode(hmac, g_key, type, g_selfId, nextSeq(), payload, len, buf, sizeof(buf));
    if (n == 0) return;
    g_udp.beginPacket(p.ip, p.port);
    g_udp.write(buf, n);
    g_udp.endPacket();
}

void sendHello(Peer& p) {
    uint8_t payload[32 + MAX_NODE_NAME];
    memcpy(payload, g_mesh->getIdentity().getPublicKey(), 32);
    const char* name = g_mesh->getIdentity().getNodeName();
    size_t nl = strnlen(name, MAX_NODE_NAME);
    memcpy(payload + 32, name, nl);
    sendFrame(p, ezlink::kTypeHello, payload, 32 + nl);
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
    ezlink::Frame f;
    if (ezlink::decode(hmac, g_key, buf, len, f) != ezlink::Decode::Ok) {
        g_badFrames++;
        return;
    }
    if (memcmp(f.sender, g_selfId, ezlink::kIdLen) == 0) return;  // our own echo

    Peer* p = findById(f.sender);
    if (!p) p = findByAddr(from, fromPort);
    if (!p) p = addPeer(from, fromPort);
    if (!p) return;
    if (!p->idKnown) {
        memcpy(p->id, f.sender, ezlink::kIdLen);
        p->idKnown = true;
        applyFloor(*p);
    }
    if (!p->replay.accept(f.seq)) {
        g_replayed++;
        return;
    }
    g_replayDirty = true;
    uint32_t now = millis();
    bool wasLive = live(*p, now);
    // Only a HELLO moves a known peer to a new address, so a frame
    // re-sent from elsewhere cannot redirect our traffic.
    if (f.type == ezlink::kTypeHello) {
        p->ip = from;
        p->port = fromPort;
    }
    p->lastRx = now;

    if (f.type == ezlink::kTypeHello) {
        if (f.payloadLen < 32 || memcmp(f.payload, f.sender, ezlink::kIdLen) != 0) return;
        memcpy(p->pub, f.payload, 32);
        size_t nl = f.payloadLen - 32;
        if (nl > MAX_NODE_NAME) nl = MAX_NODE_NAME;
        for (size_t i = 0; i < nl; i++) {
            char c = (char)f.payload[32 + i];
            p->name[i] = (c >= 0x20 && c <= 0x7E) ? c : '?';
        }
        p->name[nl] = '\0';
        if (!p->helloSeen || !wasLive) {
            Serial.printf("link peer up %s %s\n", p->ip.toString().c_str(), p->name);
            sendHello(*p);  // answer at once so the other side goes live too
        }
        p->helloSeen = true;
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
    g_udp.begin(kUdpPort);
    char host[24];
    char shortId[8];
    g_mesh->getIdentity().getShortId(shortId);
    snprintf(host, sizeof(host), "ezhome-%s", shortId);
    if (MDNS.begin(host)) {
        MDNS.addService("ezhome", "tcp", kUdpPort);
        MDNS.addServiceTxt("ezhome", "tcp", "transport", "udp");
        MDNS.addServiceTxt("ezhome", "tcp", "v", "1");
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
    loadSeq();
    loadReplayFloors();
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
    if (g_replayDirty && now - g_replaySavedAt >= kReplaySaveMs) {
        g_replaySavedAt = now;
        g_replayDirty = false;
        saveReplayFloors();
    }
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
    // their replay windows afresh under the new key.
    for (auto& p : g_peers) {
        p.replay.reset();
        p.lastRx = 0;
        p.helloSeen = false;
    }
    g_floorCount = 0;
    saveReplayFloors();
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
    Serial.printf("link udp=%u started=%s live=%u bad=%lu replay=%lu lan_rx=%lu suppressed=%lu expired=%lu\n",
                  (unsigned)kUdpPort, g_started ? "yes" : "no", (unsigned)livePeers(),
                  (unsigned long)g_badFrames, (unsigned long)g_replayed,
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

}  // namespace lanlink
