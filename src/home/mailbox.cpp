#include "mailbox.h"

#include <FS.h>
#include <LittleFS.h>
#include <Preferences.h>
#include <time.h>

#include <algorithm>
#include <cstring>
#include <vector>

#include "../mesh/identity.h"
#include "../mesh/meshcore.h"
#include "../util/ez_crypto.h"
#include "admin.h"
#include "admin_proto.h"
#include "lan_link.h"
#include "lan_log.h"
#include "link_proto.h"
#include "mailbox_store.h"
#include "mesh_link.h"
#include "mesh_link_proto.h"

namespace mailbox {
namespace {

constexpr const char* kNs = "ezhome";
constexpr const char* kContactsKey = "mb_contacts";
constexpr const char* kPath = "/mbox.dat";
constexpr size_t kSlots = 512;
constexpr uint32_t kMaxAgeSec = 7 * 24 * 3600;
constexpr uint32_t kAwayAfterMs = 15 * 60 * 1000;
constexpr uint32_t kExpireEveryMs = 10 * 60 * 1000;
// Slots one source hash may fill. The filter only sees two public bytes,
// so forged DMs from one hash can no longer evict everyone else's mail.
constexpr size_t kPerSenderSlots = 64;
// Per-entry header inside a `collect` body: [id:4][age:4][len:1].
constexpr size_t kCollectEntryHdr = 9;

class FileBackend : public ezmbox::Backend {
public:
    bool open() {
        if (!LittleFS.exists(kPath)) {
            File f = LittleFS.open(kPath, "w");
            if (!f) return false;
            uint8_t zero[256] = {};
            size_t total = kSlots * ezmbox::kSlotLen;
            for (size_t o = 0; o < total; o += sizeof(zero)) {
                size_t n = total - o < sizeof(zero) ? total - o : sizeof(zero);
                if (f.write(zero, n) != n) {
                    f.close();
                    return false;
                }
            }
            f.close();
        }
        _f = LittleFS.open(kPath, "r+");
        return (bool)_f;
    }
    bool read(size_t off, uint8_t* buf, size_t n) override {
        if (!_f || !_f.seek(off)) return false;
        return _f.read(buf, n) == n;
    }
    bool write(size_t off, const uint8_t* buf, size_t n) override {
        if (!_f || !_f.seek(off)) return false;
        return _f.write(buf, n) == n;
    }
    // One flush per store operation instead of one per write.
    bool sync() override {
        if (!_f) return false;
        _f.flush();
        return true;
    }

private:
    File _f;
};

MeshCore* g_mesh = nullptr;
FileBackend g_backend;
ezmbox::Store g_store(g_backend, kSlots);
bool g_ready = false;
uint8_t g_contacts[32] = {};
bool g_explicitAway = false;
uint32_t g_lastOwnerSeen = 0;  // millis; 0 = not since boot
uint32_t g_lastExpire = 0;
uint32_t g_stored = 0;
uint32_t g_delivered = 0;
// Ids deleted here (ack or a peer's delete), so a peer that missed the
// delete cannot put the entry back during reconciliation.
ezmlink::Tombstones g_tombstones;

bool sha256(const uint8_t* d, size_t n, uint8_t out[32]) { return ezcrypto::sha256(d, n, out); }

uint32_t nowUnix() {
    time_t t = time(nullptr);
    return t > 1577836800 ? (uint32_t)t : 0;  // 2020-01-01: clock set
}

void loadContacts() {
    Preferences prefs;
    if (!prefs.begin(kNs, true)) return;
    if (prefs.getBytesLength(kContactsKey) == sizeof(g_contacts)) {
        prefs.getBytes(kContactsKey, g_contacts, sizeof(g_contacts));
    }
    prefs.end();
}

bool saveContacts() {
    Preferences prefs;
    if (!prefs.begin(kNs, false)) return false;
    bool ok = prefs.putBytes(kContactsKey, g_contacts, sizeof(g_contacts)) == sizeof(g_contacts);
    prefs.end();
    return ok;
}

size_t contactCount() {
    size_t n = 0;
    for (uint8_t b : g_contacts) n += __builtin_popcount(b);
    return n;
}

// Payload offset inside a raw MeshCore packet, or 0 if malformed.
bool payloadOf(const uint8_t* raw, size_t len, const uint8_t*& payload, size_t& plen,
               uint8_t& type) {
    MeshPacket pkt;
    if (pkt.deserialize(raw, len) == 0 || !pkt.isValid()) return false;
    type = pkt.getPayloadType();
    // The payload is the tail of the raw packet.
    if (pkt.payloadLen > len) return false;
    payload = raw + len - pkt.payloadLen;
    plen = pkt.payloadLen;
    return true;
}

bool ownerHash(uint8_t& h) {
    const uint8_t* o = homeadmin::ownerPub();
    if (!o) return false;
    h = o[0];
    return true;
}

void sharePut(uint32_t storedAt, const uint8_t* raw, size_t len) {
    const uint8_t* o = homeadmin::ownerPub();
    if (!o) return;
    uint8_t buf[8 + 4 + ezmbox::kMaxRaw];
    memcpy(buf, o, 8);
    for (int i = 0; i < 4; i++) buf[8 + i] = (uint8_t)(storedAt >> (8 * i));
    memcpy(buf + 12, raw, len);
    lanlink::shareMailbox(ezlink::kTypeMboxPut, buf, 12 + len);
}

// Queues a new entry for peers that are not live on the LAN.
void notePutById(const uint8_t* raw, size_t len) {
    const uint8_t* payload;
    size_t plen;
    uint8_t type;
    if (payloadOf(raw, len, payload, plen, type)) meshlink::notePut(ezmbox::entryId(sha256, payload, plen));
}

void shareDel(const uint32_t* ids, size_t n) {
    const uint8_t* o = homeadmin::ownerPub();
    if (!o || n == 0) return;
    uint8_t buf[8 + 4 * 32];
    memcpy(buf, o, 8);
    size_t used = 0;
    for (size_t i = 0; i < n && used < 32; i++, used++) {
        for (int k = 0; k < 4; k++) buf[8 + 4 * used + k] = (uint8_t)(ids[i] >> (8 * k));
    }
    lanlink::shareMailbox(ezlink::kTypeMboxDel, buf, 8 + 4 * used);
    meshlink::noteDel(ids, n);
}

uint32_t g_ownerAdvertTs = 0;  // newest signed owner ADVERT timestamp

bool ownerAdvertFresh(const MeshPacket& pkt) {
    // ADVERT: [pub:32][ts:4][sig:64][app data <= 32], signed over pub||ts||app.
    constexpr size_t kSigOff = 36, kAppOff = 100, kMaxAppData = 32;
    if (pkt.payloadLen < kAppOff) return false;
    uint32_t ts;
    memcpy(&ts, pkt.payload + 32, 4);
    if (ts <= g_ownerAdvertTs) return false;  // replay of an older ADVERT
    uint8_t msg[kAppOff + kMaxAppData];
    size_t appLen = pkt.payloadLen - kAppOff;
    if (appLen > kMaxAppData) return false;
    memcpy(msg, pkt.payload, 36);
    memcpy(msg + 36, pkt.payload + kAppOff, appLen);
    if (!Identity::verify(msg, 36 + appLen, pkt.payload + kSigOff, pkt.payload)) return false;
    g_ownerAdvertTs = ts;
    return true;
}

bool storeRaw(const uint8_t* raw, size_t len, uint32_t storedAt, bool share) {
    const uint8_t* payload;
    size_t plen;
    uint8_t type;
    if (!payloadOf(raw, len, payload, plen, type)) return false;
    uint32_t id = ezmbox::entryId(sha256, payload, plen);
    // Group by the DM's src_hash so the per-sender quota applies.
    uint8_t group = plen >= 2 ? payload[1] : 0;
    if (!g_store.put(id, storedAt, raw, len, group)) return false;
    g_stored++;
    Serial.printf("mbox stored %08lx (%u held)\n", (unsigned long)id, (unsigned)g_store.count());
    if (share) {
        sharePut(storedAt, raw, len);
        notePutById(raw, len);
    }
    return true;
}

void putU32(uint8_t* p, uint32_t v) {
    for (int i = 0; i < 4; i++) p[i] = (uint8_t)(v >> (8 * i));
}

bool parseHexU32(const char*& s, uint32_t& out) {
    while (*s == ' ') s++;
    uint8_t b[4];
    for (int i = 0; i < 4; i++) {
        uint8_t v = 0;
        for (int k = 0; k < 2; k++) {
            char c = *s++;
            v <<= 4;
            if (c >= '0' && c <= '9') v |= c - '0';
            else if (c >= 'a' && c <= 'f') v |= c - 'a' + 10;
            else if (c >= 'A' && c <= 'F') v |= c - 'A' + 10;
            else return false;
        }
        b[i] = v;
    }
    // ids are written big-endian in hex, as printed by the node.
    out = ((uint32_t)b[0] << 24) | ((uint32_t)b[1] << 16) | ((uint32_t)b[2] << 8) | b[3];
    return true;
}

}  // namespace

void begin(MeshCore* mesh) {
    g_mesh = mesh;
    loadContacts();
    if (!LittleFS.begin(true)) {
        Serial.println("mbox LittleFS mount failed; mailbox disabled");
    } else if (!g_backend.open()) {
        Serial.println("mbox could not open store; mailbox disabled");
    } else {
        g_store.setGroupQuota(kPerSenderSlots);
        g_store.load();
        g_ready = true;
    }
    mesh->setFirstSeenHook(onPacket);
    Serial.printf("mbox %s held=%u contacts=%u\n", g_ready ? "ready" : "off",
                  (unsigned)g_store.count(), (unsigned)contactCount());
}

void loop() {
    if (!g_ready) return;
    uint32_t now = millis();
    if (now - g_lastExpire >= kExpireEveryMs) {
        g_lastExpire = now;
        size_t n = g_store.expire(nowUnix(), kMaxAgeSec);
        if (n) Serial.printf("mbox expired %u\n", (unsigned)n);
    }
}

void onPacket(const uint8_t* raw, size_t len, const MeshPacket& pkt, bool fromLan) {
    lanlog::noteFirstSeen(pkt, fromLan);
    if (!fromLan) meshlink::onFirstSeen(pkt);
    uint8_t type = pkt.getPayloadType();
    const uint8_t* o = homeadmin::ownerPub();
    if (!o) return;
    if (type == PayloadType::ADVERT && pkt.payloadLen >= 32 &&
        memcmp(pkt.payload, o, 32) == 0) {
        // This hook runs before the mesh checks the signature: only a
        // signed, newer ADVERT counts as the owner being home.
        if (ownerAdvertFresh(pkt)) noteOwnerSeen();
        return;
    }
    if (!g_ready || !ownerAway()) return;
    if (!ezmbox::wantsPacket(o[0], g_contacts, type, pkt.payload, pkt.payloadLen)) return;
    if (storeRaw(raw, len, nowUnix(), true)) lanlog::logMailbox(g_store.count());
}

bool handleCommand(const String& cmd, const char* args, bool fromOwner, bool fromPrimary,
                   size_t cap,
                   uint8_t& status, uint8_t* body, size_t& bodyLen) {
    bodyLen = 0;
    auto text = [&](const String& t) {
        bodyLen = t.length() < cap ? t.length() : cap;
        memcpy(body, t.c_str(), bodyLen);
    };
    if (cmd == "contacts") {
        // 64 hex chars: bitmap of contact path hashes, bit (h & 7) of byte h >> 3.
        uint8_t bits[32];
        const char* p = args;
        for (size_t i = 0; i < 32; i++) {
            const char* q = p;
            uint8_t b = 0;
            for (int k = 0; k < 2; k++) {
                char c = *q++;
                b <<= 4;
                if (c >= '0' && c <= '9') b |= c - '0';
                else if (c >= 'a' && c <= 'f') b |= c - 'a' + 10;
                else if (c >= 'A' && c <= 'F') b |= c - 'A' + 10;
                else { text("usage: contacts <64 hex bitmap>"); status = ezadmin::kStErr; return true; }
            }
            bits[i] = b;
            p = q;
        }
        if (!fromOwner) { text("owner only"); status = ezadmin::kStDenied; return true; }
        if (!fromPrimary) { text("primary owner only"); status = ezadmin::kStDenied; return true; }
        memcpy(g_contacts, bits, sizeof(bits));
        bool ok = saveContacts();
        text("contacts=" + String((unsigned)contactCount()));
        status = ok ? ezadmin::kStOk : ezadmin::kStErr;
        return true;
    }
    if (cmd == "away" || cmd == "back") {
        if (!fromOwner) { text("owner only"); status = ezadmin::kStDenied; return true; }
        if (!fromPrimary) { text("primary owner only"); status = ezadmin::kStDenied; return true; }
        g_explicitAway = cmd == "away";
        text("away=" + String(g_explicitAway ? "yes" : "no") + " mbox=" +
             String((unsigned)g_store.count()));
        status = ezadmin::kStOk;
        return true;
    }
    if (cmd == "mbox") {
        text("mbox=" + String((unsigned)g_store.count()) + " cap=" + String((unsigned)kSlots) +
             " away=" + String(ownerAway() ? "yes" : "no") + " contacts=" +
             String((unsigned)contactCount()) + " ready=" + String(g_ready ? "yes" : "no"));
        status = ezadmin::kStOk;
        return true;
    }
    if (cmd == "collect") {
        if (!fromOwner) { text("owner only"); status = ezadmin::kStDenied; return true; }
        int max = atoi(args);
        if (max <= 0) max = 32;
        // Body: [remaining:2][n:1] then n x [id:4 BE][age_s:4][len:1][raw].
        auto entries = g_store.list();
        size_t o = 3;
        uint8_t n = 0;
        size_t skipped = 0;
        uint32_t now = nowUnix();
        uint8_t raw[ezmbox::kMaxRaw];
        for (const auto& e : entries) {
            if (n >= max) break;
            uint32_t at = 0;
            size_t len = g_store.read(e.id, raw, sizeof(raw), &at);
            if (len == 0) continue;
            // An entry too large for this reply (a long DM over the mesh)
            // is skipped rather than ending the scan, so newer entries
            // behind it are still delivered. It stays stored and counts
            // in `remaining`; the LAN transport can carry it.
            if (o + kCollectEntryHdr + len > cap) { skipped++; continue; }
            body[o] = (uint8_t)(e.id >> 24);
            body[o + 1] = (uint8_t)(e.id >> 16);
            body[o + 2] = (uint8_t)(e.id >> 8);
            body[o + 3] = (uint8_t)e.id;
            putU32(body + o + 4, (now && at && now >= at) ? now - at : 0xFFFFFFFFu);
            body[o + 8] = (uint8_t)len;
            memcpy(body + o + kCollectEntryHdr, raw, len);
            o += kCollectEntryHdr + len;
            n++;
        }
        size_t remaining = entries.size() - n;
        body[0] = (uint8_t)remaining;
        body[1] = (uint8_t)(remaining >> 8);
        body[2] = n;
        bodyLen = o;
        // When only entries too large for this transport (the mesh) are
        // left, report it so the client can fall back to the LAN.
        status = (n == 0 && skipped > 0) ? ezadmin::kStErr : ezadmin::kStOk;
        if (status == ezadmin::kStErr) text("stored message too large for the mesh; use the LAN");
        return true;
    }
    if (cmd == "ack") {
        if (!fromOwner) { text("owner only"); status = ezadmin::kStDenied; return true; }
        if (!fromPrimary) { text("primary owner only"); status = ezadmin::kStDenied; return true; }
        const char* p = args;
        uint32_t ids[64];
        size_t n = 0;
        uint32_t id;
        while (n < 64 && *p && parseHexU32(p, id)) {
            if (g_store.remove(id)) {
                g_tombstones.add(id);
                ids[n++] = id;
                g_delivered++;
            }
            while (*p == ' ') p++;
        }
        shareDel(ids, n);
        text("deleted=" + String((unsigned)n) + " mbox=" + String((unsigned)g_store.count()));
        status = ezadmin::kStOk;
        return true;
    }
    return false;
}

void noteOwnerSeen() {
    g_lastOwnerSeen = millis();
    if (g_lastOwnerSeen == 0) g_lastOwnerSeen = 1;
}

void ownerChanged() {
    memset(g_contacts, 0, sizeof(g_contacts));
    saveContacts();
    g_store.clear();
    g_explicitAway = false;
    g_lastOwnerSeen = 0;
    g_ownerAdvertTs = 0;
}

size_t count() { return g_store.count(); }

bool ownerAway() {
    if (!homeadmin::ownerPub()) return false;
    if (g_explicitAway || g_lastOwnerSeen == 0) return true;
    return millis() - g_lastOwnerSeen > kAwayAfterMs;
}

void printDetails() {
    Serial.printf("mbox ready=%s held=%u/%u away=%s contacts=%u stored=%lu delivered=%lu\n",
                  g_ready ? "yes" : "no", (unsigned)g_store.count(), (unsigned)kSlots,
                  ownerAway() ? "yes" : "no", (unsigned)contactCount(), (unsigned long)g_stored,
                  (unsigned long)g_delivered);
}

void onPeerPut(const uint8_t* payload, size_t len) {
    const uint8_t* o = homeadmin::ownerPub();
    if (!g_ready || !o || len <= 12 || len > 12 + ezmbox::kMaxRaw) return;
    if (memcmp(payload, o, 8) != 0) return;  // peer serves another owner
    uint32_t at = (uint32_t)payload[8] | ((uint32_t)payload[9] << 8) |
                  ((uint32_t)payload[10] << 16) | ((uint32_t)payload[11] << 24);
    // Store only what our own filter would have kept.
    const uint8_t* pl;
    size_t plen;
    uint8_t type;
    if (!payloadOf(payload + 12, len - 12, pl, plen, type)) return;
    if (!ezmbox::wantsPacket(o[0], g_contacts, type, pl, plen)) return;
    // Deleted here already (the peer missed the delete), or past the
    // expiry age (the copy would be dropped at the next sweep anyway).
    if (g_tombstones.has(ezmbox::entryId(sha256, pl, plen))) return;
    uint32_t now = nowUnix();
    if (now && at && now > at && now - at > kMaxAgeSec) return;
    storeRaw(payload + 12, len - 12, at, false);
}

void onPeerDel(const uint8_t* payload, size_t len) {
    const uint8_t* o = homeadmin::ownerPub();
    if (!g_ready || !o || len < 12 || (len - 8) % 4 != 0) return;
    if (memcmp(payload, o, 8) != 0) return;
    for (size_t i = 8; i + 4 <= len; i += 4) {
        uint32_t id = (uint32_t)payload[i] | ((uint32_t)payload[i + 1] << 8) |
                      ((uint32_t)payload[i + 2] << 16) | ((uint32_t)payload[i + 3] << 24);
        g_store.remove(id);
        g_tombstones.add(id);
    }
}

std::vector<uint32_t> sortedIds() {
    std::vector<uint32_t> ids;
    for (const auto& e : g_store.list()) ids.push_back(e.id);
    std::sort(ids.begin(), ids.end());
    return ids;
}

bool deleted(uint32_t id) { return g_tombstones.has(id); }

size_t readEntry(uint32_t id, uint8_t* raw, size_t cap, uint32_t* storedAt) {
    if (!g_ready) return 0;
    return g_store.read(id, raw, cap, storedAt);
}

bool ready() { return g_ready; }

bool isContactHash(uint8_t h) { return (g_contacts[h >> 3] >> (h & 7)) & 1; }

}  // namespace mailbox
