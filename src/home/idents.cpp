#include "idents.h"

#include <Crypto.h>
#include <Curve25519.h>
#include <Ed25519.h>
#include <Preferences.h>
#include <SHA512.h>
#include <esp_random.h>

#include <cstring>

#include "../mesh/companion_proto.h"
#include "../mesh/identity.h"
#include "../mesh/meshcore.h"
#include "../util/ez_crypto.h"
#include "dm_crypto.h"
#include "lan_api_proto.h"
#include "lan_log.h"
#include "path_return.h"

namespace idents {
namespace {

using companion_proto::encodePathLen;
using companion_proto::kOutPathUnknown;
using companion_proto::kPathSize;
using companion_proto::TXT_TYPE_PLAIN;

constexpr const char* kNs = "ezhome";
constexpr const char* kKey = "idents";
constexpr size_t kRecord = 17 + 32 + 32 + 2;
constexpr uint16_t kMinAdvertMin = 30;

struct Ident {
    char name[lanapi::kMaxIdentName + 1] = {};
    uint8_t seed[32] = {};
    uint8_t pub[32] = {};
    uint16_t advertMin = 0;
    uint32_t lastAdvert = 0;
    bool advertedOnce = false;
    lanapi::ReplayRing replay;
};

// ECDH secret and learned DIRECT path per (identity, peer). Small LRU:
// these identities talk to a handful of LAN-side bots' users.
struct Peer {
    bool used = false;
    uint8_t ident = 0;
    uint8_t pub[32] = {};
    uint8_t secret[32] = {};
    uint8_t outPathLenByte = kOutPathUnknown;
    uint8_t outPath[kPathSize] = {};
    uint32_t lastUsed = 0;
};

MeshCore* g_mesh = nullptr;
Ident g_ids[lanapi::kMaxIdents];
size_t g_n = 0;
Peer g_peers[16];

void wipePeersOf(size_t idx) {
    for (auto& p : g_peers) {
        if (p.used && p.ident == idx) {
            clean(p.secret, sizeof(p.secret));
            p = Peer();
        }
    }
}

bool save() {
    uint8_t blob[1 + lanapi::kMaxIdents * kRecord];
    blob[0] = (uint8_t)g_n;
    size_t o = 1;
    for (size_t i = 0; i < g_n; i++) {
        memset(blob + o, 0, 17);
        memcpy(blob + o, g_ids[i].name, strlen(g_ids[i].name));
        memcpy(blob + o + 17, g_ids[i].seed, 32);
        memcpy(blob + o + 49, g_ids[i].pub, 32);
        blob[o + 81] = (uint8_t)(g_ids[i].advertMin & 0xFF);
        blob[o + 82] = (uint8_t)(g_ids[i].advertMin >> 8);
        o += kRecord;
    }
    Preferences p;
    bool ok = p.begin(kNs, false);
    if (ok) {
        ok = g_n == 0 ? (p.remove(kKey), true) : p.putBytes(kKey, blob, o) == o;
        p.end();
    }
    clean(blob, sizeof(blob));
    return ok;
}

void load() {
    Preferences p;
    if (!p.begin(kNs, true)) return;
    uint8_t blob[1 + lanapi::kMaxIdents * kRecord];
    size_t len = p.isKey(kKey) ? p.getBytes(kKey, blob, sizeof(blob)) : 0;
    p.end();
    g_n = 0;
    if (len >= 1 && blob[0] <= lanapi::kMaxIdents && len == 1 + blob[0] * kRecord) {
        for (size_t i = 0; i < blob[0]; i++) {
            const uint8_t* r = blob + 1 + i * kRecord;
            Ident& id = g_ids[g_n];
            id = Ident();
            memcpy(id.name, r, 16);
            id.name[16] = 0;
            memcpy(id.seed, r + 17, 32);
            memcpy(id.pub, r + 49, 32);
            id.advertMin = (uint16_t)(r[81] | (r[82] << 8));
            if (!lanapi::validIdentName(id.name)) continue;
            g_n++;
        }
    }
    clean(blob, sizeof(blob));
}

int findByName(const char* name) {
    for (size_t i = 0; i < g_n; i++) {
        if (strcmp(g_ids[i].name, name) == 0) return (int)i;
    }
    return -1;
}

// X25519 secret between identity `idx` and an Ed25519 peer key, as
// Identity::calcSharedSecret.
bool calcSecret(size_t idx, const uint8_t* peerPub, uint8_t out[32]) {
    SHA512 sha;
    uint8_t h[64];
    sha.reset();
    sha.update(g_ids[idx].seed, 32);
    sha.finalize(h, 64);
    uint8_t priv[32];
    memcpy(priv, h, 32);
    priv[0] &= 0xF8;
    priv[31] &= 0x7F;
    priv[31] |= 0x40;
    uint8_t xpub[32];
    bool ok = Identity::ed25519PubKeyToX25519(peerPub, xpub) && Curve25519::eval(out, priv, xpub);
    clean(priv, 32);
    clean(h, 64);
    return ok;
}

Peer* peerFor(size_t idx, const uint8_t* pub) {
    uint32_t now = millis();
    Peer* lru = &g_peers[0];
    for (auto& p : g_peers) {
        if (p.used && p.ident == idx && memcmp(p.pub, pub, 32) == 0) {
            p.lastUsed = now;
            return &p;
        }
        if (!p.used) lru = &p;
        else if (lru->used && (int32_t)(p.lastUsed - lru->lastUsed) < 0) lru = &p;
    }
    Peer fresh;
    fresh.used = true;
    fresh.ident = (uint8_t)idx;
    memcpy(fresh.pub, pub, 32);
    fresh.lastUsed = now;
    if (!calcSecret(idx, pub, fresh.secret)) return nullptr;
    clean(lru->secret, sizeof(lru->secret));
    *lru = fresh;
    clean(fresh.secret, sizeof(fresh.secret));
    return lru;
}

bool isFlood(const ParsedPacket& in) {
    return in.routeType == RouteType::FLOOD || in.routeType == RouteType::TRANSPORT_FLOOD;
}

// Finds the identity and the heard node that decrypt this datagram
// ([dest][src][mac:2][ct]).
size_t decrypt(const ParsedPacket& in, uint8_t* plain, size_t& identOut, const NodeInfo*& fromOut,
               Peer*& peerOut) {
    if (in.payloadLen < 4 + 16 || g_n == 0) return 0;
    uint8_t pubs[lanapi::kMaxIdents][32];
    for (size_t i = 0; i < g_n; i++) memcpy(pubs[i], g_ids[i].pub, 32);
    for (int i = lanapi::nextIdentForHash(pubs, g_n, in.payload[0], -1); i >= 0;
         i = lanapi::nextIdentForHash(pubs, g_n, in.payload[0], i)) {
        for (const auto& n : g_mesh->getNodes()) {
            if (!n.hasPublicKey || n.publicKey[0] != in.payload[1]) continue;
            Peer* p = peerFor((size_t)i, n.publicKey);
            if (!p) continue;
            size_t len = homedm::macThenDecrypt(p->secret, in.payload + 2, in.payloadLen - 2, plain);
            if (len > 0) {
                identOut = (size_t)i;
                fromOut = &n;
                peerOut = p;
                return len;
            }
        }
    }
    return 0;
}

bool sendToPeer(MeshPacket& pkt, const Peer& p, uint8_t type) {
    if (p.outPathLenByte != kOutPathUnknown) {
        uint8_t hs = (p.outPathLenByte >> 6) + 1;
        uint8_t hops = p.outPathLenByte & 0x3F;
        pkt.header = makeHeader(RouteType::DIRECT, type);
        pkt.pathHashSize = hs;
        pkt.pathLen = hops * hs;
        memcpy(pkt.path, p.outPath, pkt.pathLen);
    } else {
        pkt.header = makeHeader(RouteType::FLOOD, type);
    }
    return g_mesh->sendLocal(pkt);
}

// PATH return from identity `idx` to a peer whose flood packet we got
// (upstream createPathReturn), optionally carrying an ACK.
bool sendPathReturn(size_t idx, Peer& p, const ParsedPacket& in, const uint8_t* ack, bool direct) {
    if (!home_path::pathReturnFits(in.pathLen, 4)) return false;
    uint8_t data[MAX_PACKET_PAYLOAD];
    size_t n = 0;
    data[n++] = encodePathLen(in.pathLen, in.pathHashSize);
    memcpy(data + n, in.path, in.pathLen);
    n += in.pathLen;
    if (ack) {
        data[n++] = PayloadType::ACK;
        memcpy(data + n, ack, 4);
    } else {
        data[n++] = 0xFF;
        uint32_t r = esp_random();
        memcpy(data + n, &r, 4);
    }
    n += 4;
    MeshPacket pkt;
    pkt.clear();
    pkt.payload[0] = p.pub[0];
    pkt.payload[1] = g_ids[idx].pub[0];
    size_t enc = homedm::encryptThenMac(p.secret, data, n, pkt.payload + 2);
    if (enc == 0) return false;
    pkt.payloadLen = 2 + enc;
    if (direct) return sendToPeer(pkt, p, PayloadType::PATH);
    pkt.header = makeHeader(RouteType::FLOOD, PayloadType::PATH);
    return g_mesh->sendLocal(pkt);
}

bool sendAdvert(size_t idx) {
    const Ident& id = g_ids[idx];
    MeshPacket pkt;
    pkt.clear();
    pkt.header = makeHeader(RouteType::FLOOD, PayloadType::ADVERT);
    uint32_t ts = g_mesh->nextWireTime();
    if (ts == 0) return false;
    uint8_t app[32];
    size_t appLen = 0;
    app[appLen++] = 0x81;  // has name + chat client
    size_t nameLen = strlen(id.name);
    memcpy(app + appLen, id.name, nameLen);
    appLen += nameLen;
    uint8_t msg[32 + 4 + 32];
    memcpy(msg, id.pub, 32);
    memcpy(msg + 32, &ts, 4);
    memcpy(msg + 36, app, appLen);
    uint8_t sig[64];
    Ed25519::sign(sig, id.seed, id.pub, msg, 36 + appLen);
    size_t o = 0;
    memcpy(pkt.payload + o, id.pub, 32); o += 32;
    memcpy(pkt.payload + o, &ts, 4); o += 4;
    memcpy(pkt.payload + o, sig, 64); o += 64;
    memcpy(pkt.payload + o, app, appLen); o += appLen;
    pkt.payloadLen = o;
    return g_mesh->sendLocal(pkt);
}

String hex6(const uint8_t* p) {
    char b[13];
    for (int i = 0; i < 6; i++) snprintf(b + 2 * i, 3, "%02x", p[i]);
    return b;
}

String listText() {
    if (g_n == 0) return "no identities";
    String s;
    for (size_t i = 0; i < g_n; i++) {
        if (i) s += ", ";
        s += String(g_ids[i].name) + ":" + hex6(g_ids[i].pub) + " adv=" + g_ids[i].advertMin + "m";
    }
    return s;
}

}  // namespace

void begin(MeshCore* mesh) {
    g_mesh = mesh;
    load();
}

void loop() {
    if (!g_mesh) return;
    uint32_t now = millis();
    for (size_t i = 0; i < g_n; i++) {
        Ident& id = g_ids[i];
        if (id.advertMin == 0) continue;
        uint32_t every = (uint32_t)id.advertMin * 60000UL;
        // First auto advert a minute after boot, spread per identity.
        uint32_t due = id.advertedOnce ? id.lastAdvert + every : 60000UL + 15000UL * i;
        if ((int32_t)(now - due) < 0) continue;
        id.advertedOnce = true;
        id.lastAdvert = now;
        sendAdvert(i);
    }
}

bool onTextMsg(const ParsedPacket& in) {
    uint8_t plain[MAX_PACKET_PAYLOAD + 1];
    size_t idx = 0;
    const NodeInfo* from = nullptr;
    Peer* p = nullptr;
    size_t len = decrypt(in, plain, idx, from, p);
    if (len <= 5) return false;
    plain[len] = 0;
    if ((plain[4] >> 2) != TXT_TYPE_PLAIN) return true;
    size_t textLen = strnlen((const char*)plain + 5, len - 5);
    // ACK = sha256(timestamp + flags + text + sender pubkey)[0..4]
    uint8_t hashIn[5 + lanapi::kMaxText + 32];
    size_t h = 5 + (textLen > lanapi::kMaxText ? lanapi::kMaxText : textLen);
    memcpy(hashIn, plain, h);
    memcpy(hashIn + h, from->publicKey, 32);
    uint8_t digest[32];
    ezcrypto::sha256(hashIn, h + 32, digest);
    uint8_t ack[4];
    memcpy(ack, digest, 4);
    uint32_t ackU;
    memcpy(&ackU, ack, 4);
    if (!g_ids[idx].replay.seen(in.payload[1], ackU)) {
        uint32_t ts;
        memcpy(&ts, plain, 4);
        lanlog::logDm(g_ids[idx].name, *from, plain + 5, textLen, ts, in);
    }
    if (isFlood(in)) {
        sendPathReturn(idx, *p, in, ack, false);
    } else {
        MeshPacket pkt;
        pkt.clear();
        memcpy(pkt.payload, ack, 4);
        pkt.payloadLen = 4;
        sendToPeer(pkt, *p, PayloadType::ACK);
    }
    return true;
}

bool onPath(const ParsedPacket& in) {
    uint8_t plain[MAX_PACKET_PAYLOAD + 1];
    size_t idx = 0;
    const NodeInfo* from = nullptr;
    Peer* p = nullptr;
    size_t len = decrypt(in, plain, idx, from, p);
    if (len < 1) return false;
    uint8_t plb = plain[0];
    uint8_t hs = (plb >> 6) + 1;
    size_t pathBytes = (size_t)(plb & 0x3F) * hs;
    if (hs > MAX_PATH_HASH_SIZE || 1 + pathBytes > len || pathBytes > kPathSize) return true;
    p->outPathLenByte = plb;
    memset(p->outPath, 0, sizeof(p->outPath));
    memcpy(p->outPath, plain + 1, pathBytes);
    // Upstream answers a flooded PATH with a reciprocal one sent DIRECT.
    if (isFlood(in)) sendPathReturn(idx, *p, in, nullptr, true);
    return true;
}

size_t count() { return g_n; }

bool exists(const char* name) { return findByName(name) >= 0; }

String sendDm(const char* name, const uint8_t* prefix, size_t prefixLen, const char* text,
              size_t len, uint32_t* idOut) {
    int idx = findByName(name);
    if (idx < 0) return "unknown identity";
    if (prefixLen < 2) return "to: give at least 4 hex digits";
    const NodeInfo* to = nullptr;
    for (const auto& n : g_mesh->getNodes()) {
        if (!n.hasPublicKey || memcmp(n.publicKey, prefix, prefixLen) != 0) continue;
        if (to) return "to: prefix matches several nodes";
        to = &n;
    }
    if (!to) return "to: no heard node with that key";
    Peer* p = peerFor((size_t)idx, to->publicKey);
    if (!p) return "key exchange failed";
    size_t textLen = lanapi::utf8Prefix(text, len, lanapi::kMaxText);
    uint32_t ts = g_mesh->nextWireTime();
    if (ts == 0) return "clock exhausted";
    uint8_t plain[5 + lanapi::kMaxText];
    memcpy(plain, &ts, 4);
    plain[4] = 0;  // plain text, attempt 0
    memcpy(plain + 5, text, textLen);
    MeshPacket pkt;
    pkt.clear();
    pkt.payload[0] = to->publicKey[0];
    pkt.payload[1] = g_ids[idx].pub[0];
    size_t enc = homedm::encryptThenMac(p->secret, plain, 5 + textLen, pkt.payload + 2);
    if (enc == 0 || 2 + enc > MAX_PACKET_PAYLOAD) return "encrypt failed";
    pkt.payloadLen = 2 + enc;
    if (idOut) *idOut = lanlog::packetId(pkt.payload, pkt.payloadLen);
    if (!sendToPeer(pkt, *p, PayloadType::TXT_MSG)) return "tx queue full";
    return "";
}

String statusText() { return String("idents ") + g_n + ": " + listText(); }

bool handleCommand(const String& cmd, const char* args, bool owner, String& reply, bool& ok) {
    if (cmd != "ident") return false;
    ok = true;
    if (!owner) { reply = "owner only"; ok = false; return true; }
    char buf[64];
    strncpy(buf, args ? args : "", sizeof(buf) - 1);
    buf[sizeof(buf) - 1] = 0;
    char* tok = nullptr;
    char* sub = strtok_r(buf, " ", &tok);
    char* name = sub ? strtok_r(nullptr, " ", &tok) : nullptr;
    char* arg = name ? strtok_r(nullptr, " ", &tok) : nullptr;
    if (!sub || strcmp(sub, "list") == 0) { reply = listText(); return true; }
    if (!name || !lanapi::validIdentName(name)) {
        reply = "usage: ident add|del|advert <name> (1-16 of A-Z a-z 0-9 _ . -)";
        ok = false;
        return true;
    }
    int idx = findByName(name);
    if (strcmp(sub, "add") == 0) {
        if (idx >= 0) { reply = "identity exists"; ok = false; return true; }
        if (g_n >= lanapi::kMaxIdents) { reply = "at most 4 identities"; ok = false; return true; }
        if (g_mesh && strcmp(g_mesh->getIdentity().getNodeName(), name) == 0) {
            reply = "name is the node's own";
            ok = false;
            return true;
        }
        Ident& id = g_ids[g_n];
        id = Ident();
        strncpy(id.name, name, sizeof(id.name) - 1);
        esp_fill_random(id.seed, sizeof(id.seed));
        Ed25519::derivePublicKey(id.pub, id.seed);
        g_n++;
        if (!save()) {
            g_n--;
            clean(id.seed, sizeof(id.seed));
            reply = "nvs write failed";
            ok = false;
            return true;
        }
        reply = String("added ") + name + " " + hex6(id.pub);
        return true;
    }
    if (idx < 0) { reply = "no such identity"; ok = false; return true; }
    if (strcmp(sub, "del") == 0) {
        wipePeersOf((size_t)idx);
        Ident removed = g_ids[idx];
        for (size_t i = (size_t)idx; i + 1 < g_n; i++) g_ids[i] = g_ids[i + 1];
        g_n--;
        clean(g_ids[g_n].seed, sizeof(g_ids[g_n].seed));
        // Peer entries name identities by index; the shift invalidates them.
        for (auto& p : g_peers) {
            if (p.used) { clean(p.secret, sizeof(p.secret)); p = Peer(); }
        }
        if (!save()) {
            reply = "nvs write failed";
            ok = false;
        } else {
            reply = String("deleted ") + name;
        }
        clean(removed.seed, sizeof(removed.seed));
        return true;
    }
    if (strcmp(sub, "advert") == 0) {
        if (!arg || strcmp(arg, "now") == 0) {
            ok = g_mesh && sendAdvert((size_t)idx);
            reply = ok ? String("advert sent for ") + name : String("advert failed");
            return true;
        }
        char* end = nullptr;
        long m = strtol(arg, &end, 10);
        if (!end || *end || m < 0 || m > 10080 || (m > 0 && m < kMinAdvertMin)) {
            reply = "interval: 0 (off) or 30..10080 minutes";
            ok = false;
            return true;
        }
        g_ids[idx].advertMin = (uint16_t)m;
        g_ids[idx].advertedOnce = true;
        g_ids[idx].lastAdvert = millis();
        ok = save();
        reply = ok ? String("advert every ") + m + " min" : String("nvs write failed");
        return true;
    }
    reply = "usage: ident [list|add|del|advert]";
    ok = false;
    return true;
}

}  // namespace idents
