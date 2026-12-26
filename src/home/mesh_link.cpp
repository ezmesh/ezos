#include "mesh_link.h"

#include <Preferences.h>
#include <WiFi.h>
#include <esp_random.h>

#include <cstring>
#include <vector>

#include "../mesh/identity.h"
#include "../mesh/meshcore.h"
#include "../util/ez_crypto.h"
#include "admin.h"
#include "lan_link.h"
#include "link_proto.h"
#include "mailbox.h"
#include "mailbox_store.h"
#include "mesh_link_proto.h"

namespace meshlink {
namespace {

constexpr const char* kNs = "ezhome";
constexpr const char* kPeersKey = "lm_peers";
constexpr const char* kEnabledKey = "lm_mesh";
constexpr size_t kMaxPeers = 4;
constexpr size_t kPeerRecLen = 32 + 4;
// Outbound mesh frames, all peers together.
constexpr uint32_t kOutPerMin = 6;
constexpr uint32_t kOutBurst = 3;
// Inbound frames accepted per peer (each may write flash).
constexpr uint32_t kInPerMin = 12;
constexpr uint32_t kInBurst = 6;
// Mailbox frames over the LAN during reconciliation: below the peer's
// inbound cap of 3/s (lan_link.cpp).
constexpr uint32_t kLanGapMs = 500;
constexpr uint32_t kSumEveryMs = 30 * 60 * 1000;
constexpr uint32_t kPathMaxAgeMs = 24 * 3600 * 1000UL;
constexpr uint32_t kTickMs = 1000;

struct Peer {
    bool used = false;
    uint8_t pub[32] = {};
    ezmlink::Replay replay;
    ezmlink::Reassembler parts;
    ezmlink::MinuteBucket inBucket{kInPerMin, kInBurst};
    ezmlink::Pending pending;
    ezmlink::Mode mode = ezmlink::Mode::Off;
    uint32_t lanLastRx = 0;  // our own memory; lanlink forgets idle peers
    bool listed = false;
    // Path to the peer (hash bytes in send order), 0 = unknown.
    uint8_t path[MAX_PATH_SIZE] = {};
    uint8_t pathLen = 0;
    uint8_t pathHashSize = 1;
    uint32_t pathAt = 0;
    uint32_t pathAdvertTs = 0;
    // Our id list being sent (reconciliation).
    bool idsActive = false;
    bool idsViaLan = false;
    uint8_t idsFlags = 0;
    uint32_t idsCursor = 0;
    uint32_t lastSum = 0;
    uint32_t lastLanSend = 0;
    uint8_t xfer = 0;
    uint32_t sent = 0, recv = 0;
};

MeshCore* g_mesh = nullptr;
Peer g_peers[kMaxPeers];
bool g_enabled = true;
uint32_t g_seq = 0;
uint32_t g_lastTick = 0;
ezmlink::MinuteBucket g_out{kOutPerMin, kOutBurst};
uint32_t g_sent = 0, g_recv = 0, g_dropped = 0, g_bad = 0, g_replay = 0;

bool hmac(const uint8_t* key, size_t keyLen, const uint8_t* data, size_t len, uint8_t out[32]) {
    return ezcrypto::hmacSha256(key, keyLen, data, len, out);
}

bool sha256(const uint8_t* d, size_t n, uint8_t out[32]) { return ezcrypto::sha256(d, n, out); }

const uint8_t* selfPub() { return g_mesh->getIdentity().getPublicKey(); }

void savePeers() {
    uint8_t blob[kMaxPeers * kPeerRecLen];
    size_t n = 0;
    for (const auto& p : g_peers) {
        if (!p.used) continue;
        memcpy(blob + n * kPeerRecLen, p.pub, 32);
        uint32_t b = p.replay.boot();
        for (int i = 0; i < 4; i++) blob[n * kPeerRecLen + 32 + i] = (uint8_t)(b >> (8 * i));
        n++;
    }
    Preferences prefs;
    if (!prefs.begin(kNs, false)) return;
    if (n) prefs.putBytes(kPeersKey, blob, n * kPeerRecLen);
    else prefs.remove(kPeersKey);
    prefs.end();
}

void loadPeers() {
    Preferences prefs;
    if (!prefs.begin(kNs, true)) return;
    g_enabled = prefs.getUChar(kEnabledKey, 1) != 0;
    size_t len = prefs.getBytesLength(kPeersKey);
    uint8_t blob[kMaxPeers * kPeerRecLen];
    if (len && len % kPeerRecLen == 0 && len <= sizeof(blob) &&
        prefs.getBytes(kPeersKey, blob, len) == len) {
        for (size_t i = 0; i < len / kPeerRecLen; i++) {
            Peer& p = g_peers[i];
            p.used = true;
            memcpy(p.pub, blob + i * kPeerRecLen, 32);
            const uint8_t* b = blob + i * kPeerRecLen + 32;
            p.replay.restore((uint32_t)b[0] | ((uint32_t)b[1] << 8) | ((uint32_t)b[2] << 16) |
                             ((uint32_t)b[3] << 24));
        }
    }
    prefs.end();
}

Peer* findByPub(const uint8_t* pub) {
    for (auto& p : g_peers) {
        if (p.used && memcmp(p.pub, pub, 32) == 0) return &p;
    }
    return nullptr;
}

Peer* findById(const uint8_t* id) {
    for (auto& p : g_peers) {
        if (p.used && memcmp(p.pub, id, ezmlink::kIdLen) == 0) return &p;
    }
    return nullptr;
}

const uint8_t* owner() { return homeadmin::ownerPub(); }

// Stores the reverse of a path heard from the peer as our route to it.
void learnPath(Peer& p, const uint8_t* path, uint8_t pathLen, uint8_t hs) {
    if (hs == 0) hs = 1;
    if (pathLen % hs != 0 || pathLen > MAX_PATH_SIZE) return;
    size_t hops = pathLen / hs;
    for (size_t i = 0; i < hops; i++) memcpy(p.path + i * hs, path + (hops - 1 - i) * hs, hs);
    p.pathLen = pathLen;
    p.pathHashSize = hs;
    p.pathAt = millis();
    if (p.pathAt == 0) p.pathAt = 1;
}

bool pathFresh(const Peer& p) { return p.pathAt != 0 && millis() - p.pathAt < kPathMaxAgeMs; }

// Sends one mesh frame to the peer. Takes no rate token; callers do.
bool sendMesh(Peer& p, uint8_t type, const uint8_t* payload, size_t len) {
    uint8_t key[32];
    if (!lanlink::meshKey(key)) return false;
    ezmlink::Header h{type, selfPub(), p.pub, lanlink::bootCounter(), ++g_seq};
    MeshPacket pkt;
    pkt.clear();
    size_t n = ezmlink::encode(hmac, key, h, payload, len, pkt.payload, sizeof(pkt.payload));
    memset(key, 0, sizeof(key));
    if (n == 0) return false;
    pkt.payloadLen = n;
    if (pathFresh(p)) {
        pkt.header = makeHeader(RouteType::DIRECT, PayloadType::RAW_CUSTOM);
        pkt.pathHashSize = p.pathHashSize;
        pkt.pathLen = p.pathLen;
        memcpy(pkt.path, p.path, p.pathLen);
    } else {
        pkt.header = makeHeader(RouteType::FLOOD, PayloadType::RAW_CUSTOM);
    }
    if (!g_mesh->sendLocal(pkt)) {
        g_dropped++;
        return false;
    }
    p.sent++;
    g_sent++;
    return true;
}

bool sendVia(Peer& p, bool lan, uint8_t meshType, uint8_t lanType, const uint8_t* payload, size_t len) {
    if (lan) return lanlink::sendToPeer(p.pub, lanType, payload, len);
    return sendMesh(p, meshType, payload, len);
}

void startIds(Peer& p, bool viaLan, uint8_t flags) {
    p.idsActive = true;
    p.idsViaLan = viaLan;
    p.idsFlags = flags;
    p.idsCursor = 0;
}

// Sends the next chunk of our id list. Returns true if a frame went out.
bool sendIdsChunk(Peer& p) {
    const uint8_t* o = owner();
    if (!o) { p.idsActive = false; return false; }
    auto ids = mailbox::sortedIds();
    uint8_t buf[ezlink::kMaxPayload];
    uint32_t next;
    bool last;
    size_t max = p.idsViaLan ? ezmlink::kIdsMaxLan : ezmlink::kIdsMaxMesh;
    size_t n = ezmlink::encodeIds(o, p.idsFlags, ids, p.idsCursor, max, buf, sizeof(buf), next, last);
    if (n == 0) { p.idsActive = false; return false; }
    bool ok = sendVia(p, p.idsViaLan, ezmlink::kTypeIds, ezlink::kTypeMboxIds, buf, n);
    if (ok) {
        if (last) p.idsActive = false;
        else p.idsCursor = next;
    } else if (p.idsViaLan) {
        p.idsActive = false;  // LAN went away; the next peer-up restarts it
    }
    return ok;
}

bool sendDels(Peer& p, bool lan) {
    const uint8_t* o = owner();
    if (!o) return false;
    auto ids = p.pending.takeDels(ezmlink::kDelMaxIds);
    if (ids.empty()) return false;
    uint8_t buf[ezmlink::kOwnerLen + 4 * ezmlink::kDelMaxIds];
    memcpy(buf, o, ezmlink::kOwnerLen);
    for (size_t i = 0; i < ids.size(); i++) {
        for (int k = 0; k < 4; k++) buf[ezmlink::kOwnerLen + 4 * i + k] = (uint8_t)(ids[i] >> (8 * k));
    }
    return sendVia(p, lan, ezmlink::kTypeDel, ezlink::kTypeMboxDel, buf, ezmlink::kOwnerLen + 4 * ids.size());
}

// Sends one queued entry. `tokens` is how many mesh frames may go out.
bool sendPut(Peer& p, bool lan, uint32_t tokens) {
    const uint8_t* o = owner();
    if (!o) return false;
    uint32_t id;
    while (p.pending.takePut(id)) {
        uint8_t put[ezmlink::kMaxPutPayload];
        uint32_t at = 0;
        size_t len = mailbox::readEntry(id, put + ezmlink::kPutHdr, ezmbox::kMaxRaw, &at);
        if (len == 0) continue;  // collected meanwhile
        memcpy(put, o, ezmlink::kOwnerLen);
        for (int i = 0; i < 4; i++) put[ezmlink::kOwnerLen + i] = (uint8_t)(at >> (8 * i));
        size_t total = ezmlink::kPutHdr + len;
        if (lan) return lanlink::sendToPeer(p.pub, ezlink::kTypeMboxPut, put, total);
        ezmlink::Piece pieces[ezmlink::kMaxParts];
        size_t np = ezmlink::splitPut(put, total, p.xfer++, pieces);
        if (np == 0) return false;
        if (np > tokens) {
            p.pending.put(id);  // retry when enough tokens are saved up
            return false;
        }
        for (size_t i = 0; i < np; i++) {
            g_out.take(millis());
            sendMesh(p, pieces[i].type, pieces[i].data, pieces[i].len);
        }
        return true;
    }
    return false;
}

bool sendSum(Peer& p) {
    const uint8_t* o = owner();
    if (!o) return false;
    auto ids = mailbox::sortedIds();
    uint8_t buf[ezmlink::kSumLen];
    memcpy(buf, o, ezmlink::kOwnerLen);
    buf[8] = (uint8_t)ids.size();
    buf[9] = (uint8_t)(ids.size() >> 8);
    ezmlink::digest(sha256, ids, buf + 10);
    p.lastSum = millis();
    return sendMesh(p, ezmlink::kTypeSum, buf, sizeof(buf));
}

// Handles a peer's id list chunk (either transport).
void handleIds(Peer& p, const uint8_t* payload, size_t len, bool viaLan) {
    const uint8_t* o = owner();
    if (!o || len < ezmlink::kOwnerLen || memcmp(payload, o, ezmlink::kOwnerLen) != 0) return;
    ezmlink::IdsChunk chunk;
    if (!ezmlink::decodeIds(payload, len, chunk)) { g_bad++; return; }
    std::vector<uint32_t> toPut, toDel;
    ezmlink::reconcile(mailbox::sortedIds(), [](uint32_t id, void*) { return mailbox::deleted(id); },
                       nullptr, chunk, toPut, toDel);
    for (uint32_t id : toDel) p.pending.del(id);
    for (uint32_t id : toPut) p.pending.put(id);
    if ((chunk.flags & ezmlink::kIdsFlagAnswer) && chunk.lo == 0 && !p.idsActive) {
        startIds(p, viaLan, 0);
    }
}

void handleFrame(Peer& p, const ezmlink::Frame& f) {
    const uint8_t* o = owner();
    switch (f.type) {
        case ezmlink::kTypePut:
            if (f.payloadLen > ezmlink::kPutHdr) {
                mailbox::onPeerPut(f.payload, f.payloadLen);
            }
            break;
        case ezmlink::kTypePart: {
            uint8_t put[ezmlink::kMaxParts * ezmlink::kPartChunk];
            size_t n;
            if (p.parts.add(f.payload, f.payloadLen, millis(), put, n)) mailbox::onPeerPut(put, n);
            break;
        }
        case ezmlink::kTypeDel:
            mailbox::onPeerDel(f.payload, f.payloadLen);
            if (o && f.payloadLen >= 12 && memcmp(f.payload, o, 8) == 0) {
                for (size_t i = 8; i + 4 <= f.payloadLen; i += 4) {
                    uint32_t id = (uint32_t)f.payload[i] | ((uint32_t)f.payload[i + 1] << 8) |
                                  ((uint32_t)f.payload[i + 2] << 16) | ((uint32_t)f.payload[i + 3] << 24);
                    p.pending.forget(id);
                }
            }
            break;
        case ezmlink::kTypeSum: {
            if (!o || f.payloadLen != ezmlink::kSumLen || memcmp(f.payload, o, 8) != 0) break;
            auto ids = mailbox::sortedIds();
            uint8_t d[8];
            ezmlink::digest(sha256, ids, d);
            size_t count = (size_t)f.payload[8] | ((size_t)f.payload[9] << 8);
            if (count != ids.size() || memcmp(d, f.payload + 10, 8) != 0) {
                startIds(p, false, ezmlink::kIdsFlagAnswer);
            }
            break;
        }
        case ezmlink::kTypeIds:
            handleIds(p, f.payload, f.payloadLen, false);
            break;
        default:
            break;
    }
}

void updateModes() {
    uint32_t now = millis();
    bool usable = lanlink::usable();
    for (auto& p : g_peers) {
        if (!p.used) continue;
        lanlink::PeerInfo info{};
        bool found = lanlink::peerInfo(p.pub, info);
        if (found && info.lastRx && (p.lanLastRx == 0 || (int32_t)(info.lastRx - p.lanLastRx) > 0)) {
            p.lanLastRx = info.lastRx;
        }
        p.listed = found && info.lastListed && now - info.lastListed < ezmlink::kQuietMs;
        ezmlink::FallbackInput in{now, p.lanLastRx, 0, found && info.live, usable, p.listed,
                                  g_enabled && lanlink::enabled(), true};
        ezmlink::Mode m = ezmlink::decide(in);
        if (m != p.mode) {
            Serial.printf("meshlink peer %02X%02X mode %s -> %s\n", p.pub[0], p.pub[1],
                          ezmlink::modeName(p.mode), ezmlink::modeName(m));
            if (m == ezmlink::Mode::Mesh && !p.pending.empty()) p.lastSum = 0;
            p.mode = m;
        }
    }
}

void drain() {
    uint32_t now = millis();
    for (auto& p : g_peers) {
        if (!p.used) continue;
        if (p.mode == ezmlink::Mode::Lan) {
            if (now - p.lastLanSend < kLanGapMs) continue;
            bool sent = sendDels(p, true) || (p.idsActive && p.idsViaLan && sendIdsChunk(p)) ||
                        sendPut(p, true, 1);
            if (!sent && p.pending.overflow()) {
                p.pending.clearOverflow();
                startIds(p, true, 0);
            }
            if (sent) p.lastLanSend = now;
            continue;
        }
        if (p.mode != ezmlink::Mode::Mesh) continue;
        if (!g_out.canTake(now)) return;  // shared budget used up
        if (g_out.canTake(now) && sendDels(p, false)) { g_out.take(now); continue; }
        if (p.idsActive && !p.idsViaLan) {
            if (sendIdsChunk(p)) g_out.take(now);
            continue;
        }
        uint32_t tokens = g_out.canTake(now, 2) ? 2 : 1;
        if (sendPut(p, false, tokens)) continue;
        bool due = p.pending.overflow() ||
                   (mailbox::sortedIds().size() > 0 && (p.lastSum == 0 || now - p.lastSum >= kSumEveryMs));
        if (due) {
            p.pending.clearOverflow();
            if (sendSum(p)) g_out.take(now);
            else p.lastSum = now;
        }
    }
}

size_t queued() {
    size_t n = 0;
    for (const auto& p : g_peers) n += p.used ? p.pending.size() : 0;
    return n;
}

}  // namespace

void begin(MeshCore* mesh) {
    g_mesh = mesh;
    loadPeers();
    size_t n = 0;
    for (const auto& p : g_peers) n += p.used;
    Serial.printf("meshlink %s peers=%u\n", g_enabled ? "on" : "off", (unsigned)n);
}

void loop() {
    if (!g_mesh) return;
    uint32_t now = millis();
    if (now - g_lastTick < kTickMs) return;
    g_lastTick = now;
    updateModes();
    if (mailbox::ready()) drain();
}

void onLanHello(const uint8_t pub[32]) {
    if (memcmp(pub, selfPub(), 32) == 0 || findByPub(pub)) return;
    Peer* slot = nullptr;
    for (auto& p : g_peers) {
        if (!p.used) { slot = &p; break; }
    }
    if (!slot) {
        // Replace the peer heard on the LAN longest ago.
        slot = &g_peers[0];
        for (auto& p : g_peers) {
            if ((int32_t)(p.lanLastRx - slot->lanLastRx) < 0) slot = &p;
        }
    }
    *slot = Peer();
    slot->used = true;
    memcpy(slot->pub, pub, 32);
    slot->lanLastRx = millis();
    savePeers();
    Serial.printf("meshlink learned peer %02X%02X\n", pub[0], pub[1]);
}

void onLanPeerUp(const uint8_t pub[32]) {
    Peer* p = findByPub(pub);
    if (!p) return;
    p->lanLastRx = millis();
    // The id lists exchanged now cover everything queued meanwhile.
    p->pending.clear();
    p->parts = ezmlink::Reassembler();
    startIds(*p, true, 0);
}

void onLanIds(const uint8_t pub[32], const uint8_t* payload, size_t len) {
    Peer* p = findByPub(pub);
    if (p) handleIds(*p, payload, len, true);
}

void notePut(uint32_t id) {
    for (auto& p : g_peers) {
        if (p.used && p.mode != ezmlink::Mode::Lan && p.mode != ezmlink::Mode::Off) p.pending.put(id);
    }
}

void noteDel(const uint32_t* ids, size_t n) {
    for (auto& p : g_peers) {
        if (!p.used || p.mode == ezmlink::Mode::Lan || p.mode == ezmlink::Mode::Off) continue;
        for (size_t i = 0; i < n; i++) p.pending.del(ids[i]);
    }
}

void onFirstSeen(const MeshPacket& pkt) {
    if (pkt.getPayloadType() != PayloadType::ADVERT) return;
    uint8_t rt = pkt.getRouteType();
    if (rt != RouteType::FLOOD && rt != RouteType::TRANSPORT_FLOOD) return;
    constexpr size_t kSigOff = 36, kAppOff = 100, kMaxAppData = 32;
    if (pkt.payloadLen < kAppOff) return;
    Peer* p = findByPub(pkt.payload);
    if (!p) return;
    uint32_t ts;
    memcpy(&ts, pkt.payload + 32, 4);
    if (ts <= p->pathAdvertTs) return;
    size_t appLen = pkt.payloadLen - kAppOff;
    if (appLen > kMaxAppData) return;
    uint8_t msg[kAppOff + kMaxAppData];
    memcpy(msg, pkt.payload, 36);
    memcpy(msg + 36, pkt.payload + kAppOff, appLen);
    if (!Identity::verify(msg, 36 + appLen, pkt.payload + kSigOff, pkt.payload)) return;
    p->pathAdvertTs = ts;
    learnPath(*p, pkt.path, pkt.pathLen, pkt.pathHashSize);
}

bool onRawCustom(const ParsedPacket& in) {
    if (in.payloadType != PayloadType::RAW_CUSTOM) return false;
    if (!ezmlink::looksLikeFrame(in.payload, in.payloadLen)) return false;
    if (!g_mesh || !g_enabled) return true;
    uint8_t key[32];
    if (!lanlink::meshKey(key)) return true;
    ezmlink::Frame f;
    ezmlink::Decode d = ezmlink::decode(hmac, key, in.payload, in.payloadLen, f);
    memset(key, 0, sizeof(key));
    if (d != ezmlink::Decode::Ok) { g_bad++; return true; }
    if (memcmp(f.receiver, selfPub(), ezmlink::kIdLen) != 0) return true;  // for another node
    Peer* p = findById(f.sender);
    if (!p) { g_bad++; return true; }
    bool adopted;
    if (p->replay.check(f.boot, f.seq, adopted) != ezmlink::Replay::Verdict::Ok) {
        g_replay++;
        return true;
    }
    if (adopted) savePeers();
    if (!p->inBucket.take(millis())) { g_dropped++; return true; }
    if (in.routeType == RouteType::FLOOD || in.routeType == RouteType::TRANSPORT_FLOOD) {
        learnPath(*p, in.path, in.pathLen, in.pathHashSize);
    }
    p->recv++;
    g_recv++;
    handleFrame(*p, f);
    return true;
}

bool setEnabled(bool on) {
    Preferences prefs;
    if (!prefs.begin(kNs, false)) return false;
    bool ok = prefs.putUChar(kEnabledKey, on ? 1 : 0) == 1;
    prefs.end();
    if (ok) g_enabled = on;
    return ok;
}

bool enabled() { return g_enabled; }

String statusText() {
    char buf[200];
    snprintf(buf, sizeof(buf), "mesh=%s lanoff=%s sent=%lu recv=%lu dropped=%lu queued=%u bad=%lu replay=%lu",
             g_enabled ? "on" : "off", lanlink::lanOff() ? "on" : "off", (unsigned long)g_sent,
             (unsigned long)g_recv, (unsigned long)g_dropped, (unsigned)queued(), (unsigned long)g_bad,
             (unsigned long)g_replay);
    String s = buf;
    for (const auto& p : g_peers) {
        if (!p.used) continue;
        lanlink::PeerInfo info{};
        bool found = lanlink::peerInfo(p.pub, info);
        snprintf(buf, sizeof(buf), "\npeer %02X%02X %s mode=%s route=%s q=%u tx=%lu rx=%lu", p.pub[0],
                 p.pub[1], found && info.name && info.name[0] ? info.name : "?",
                 ezmlink::modeName(p.mode),
                 pathFresh(p) ? (p.pathLen ? "direct" : "zero-hop") : "flood",
                 (unsigned)p.pending.size(), (unsigned long)p.sent, (unsigned long)p.recv);
        s += buf;
    }
    return s;
}

void printDetails() {
    String s = statusText();
    s.replace("\n", "\n  ");
    Serial.printf("meshlink %s\n", s.c_str());
}

}  // namespace meshlink
