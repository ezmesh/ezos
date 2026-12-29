#include "admin.h"
#include "battery.h"
#include "keepalive.h"
#include "power.h"
#include <Crypto.h>  // clean(): wipe that the compiler cannot elide

#include <Preferences.h>
#include <WiFi.h>
#include <WiFiUdp.h>
#include <esp_random.h>

#include <cstring>

#include "../mesh/meshcore.h"
#include "../util/ez_crypto.h"
#include "admin_proto.h"
#include "companion.h"
#include "home_ota.h"
#include "home_config.h"
#include "feeds.h"
#include "idents.h"
#include "lan_api.h"
#include "lan_log.h"
#include "lan_link.h"
#include "mailbox.h"
#include "mesh_link.h"
#include "spam_admin.h"

namespace homeadmin {
namespace {

constexpr const char* kNs = "ezhome";
constexpr const char* kAdminsKey = "admins";
constexpr uint32_t kPairWindowMs = 120 * 1000;
constexpr uint32_t kPendingMs = 120 * 1000;
constexpr int kButtonPin = 0;  // Heltec V3 PRG button, active low
constexpr uint32_t kDebounceMs = 50;

MeshCore* g_mesh = nullptr;
WiFiUDP g_udp;
bool g_udpStarted = false;
ezadmin::AdminList g_admins;

uint32_t g_windowUntil = 0;  // millis; 0 = closed
// One pairing in progress. `code` is valid once the client revealed the
// nonce behind its commit (`revealed`); only then can PRG accept it.
struct Pending {
    bool active = false;
    bool revealed = false;
    uint8_t pub[32];
    uint8_t commit[32];
    uint8_t nodeNonce[ezadmin::kPairNonceLen];
    uint32_t code = 0;
    uint32_t expires = 0;
} g_pending;

// Unauthenticated requests (INFO_REQ, PAIR_REQ from unknown keys) are
// served from a small token bucket so a flood costs neither X25519 work
// nor reply traffic beyond a few per second.
constexpr uint32_t kBucketMax = 8;
constexpr uint32_t kBucketRefillMs = 250;
uint32_t g_bucket = kBucketMax;
uint32_t g_bucketAt = 0;

bool takeToken() {
    uint32_t now = millis();
    uint32_t add = (now - g_bucketAt) / kBucketRefillMs;
    if (add > 0) {
        g_bucket = g_bucket + add > kBucketMax ? kBucketMax : g_bucket + add;
        g_bucketAt += add * kBucketRefillMs;
    }
    if (g_bucket == 0) return false;
    g_bucket--;
    return true;
}

uint32_t g_rebootAt = 0;
bool g_btnLast = false;
uint32_t g_btnChanged = 0;
uint32_t g_rejected = 0;

bool sha256(const uint8_t* d, size_t n, uint8_t out[32]) { return ezcrypto::sha256(d, n, out); }
bool gcmEnc(const uint8_t key[16], const uint8_t nonce[12], const uint8_t* aad, size_t aadLen,
            const uint8_t* pt, size_t ptLen, uint8_t* out) {
    return ezcrypto::aesGcmEncrypt(key, 16, nonce, 12, aad, aadLen, pt, ptLen, out);
}
bool gcmDec(const uint8_t key[16], const uint8_t nonce[12], const uint8_t* aad, size_t aadLen,
            const uint8_t* ct, size_t ctLen, uint8_t* out) {
    return ezcrypto::aesGcmDecrypt(key, 16, nonce, 12, aad, aadLen, ct, ctLen, out);
}
const ezadmin::Crypto kCrypto = {sha256, gcmEnc, gcmDec};

const uint8_t* selfPub() { return g_mesh->getIdentity().getPublicKey(); }

bool windowOpen() {
    return g_windowUntil != 0 && (int32_t)(g_windowUntil - millis()) > 0;
}

void pruneKeyCache();

bool saveAdmins() {
    pruneKeyCache();
    uint8_t blob[ezadmin::kAdminBlobLen];
    size_t n = g_admins.serialize(blob);
    Preferences prefs;
    if (!prefs.begin(kNs, false)) return false;
    bool ok = prefs.putBytes(kAdminsKey, blob, n) == n;
    prefs.end();
    return ok;
}

void loadAdmins() {
    Preferences prefs;
    if (!prefs.begin(kNs, true)) return;
    uint8_t blob[ezadmin::kAdminBlobLen];
    size_t n = prefs.getBytesLength(kAdminsKey);
    if (n > 0 && n <= sizeof(blob)) {
        prefs.getBytes(kAdminsKey, blob, n);
        if (!g_admins.deserialize(blob, n)) Serial.println("admin key list corrupt; unpaired");
    }
    prefs.end();
}

// Session keys of listed admins, so their requests (and forged ones that
// carry a listed id) cost no X25519 after the first.
struct KeyCacheEntry {
    bool used = false;
    uint8_t pub[32];
    uint8_t key[16];
};
KeyCacheEntry g_keyCache[ezadmin::kMaxAdmins];

bool keyFor(const uint8_t pub[32], uint8_t key[16]) {
    for (auto& e : g_keyCache) {
        if (e.used && memcmp(e.pub, pub, 32) == 0) {
            memcpy(key, e.key, 16);
            return true;
        }
    }
    uint8_t shared[32];
    if (!g_mesh->getIdentity().calcSharedSecret(pub, shared)) return false;
    bool ok = ezadmin::deriveKey(kCrypto, shared, key);
    clean(shared, sizeof(shared));
    if (ok && g_admins.findByPub(pub)) {
        // At most kMaxAdmins keys are listed, so a free slot exists once
        // pruneKeyCache() has run; slot 0 is only a fallback.
        size_t slot = 0;
        for (size_t i = 0; i < ezadmin::kMaxAdmins; i++) {
            if (!g_keyCache[i].used) { slot = i; break; }
        }
        g_keyCache[slot].used = true;
        memcpy(g_keyCache[slot].pub, pub, 32);
        memcpy(g_keyCache[slot].key, key, 16);
    }
    return ok;
}

// Drops cached keys of keys no longer listed (unpair, admin del).
void pruneKeyCache() {
    for (auto& e : g_keyCache) {
        if (e.used && !g_admins.findByPub(e.pub)) {
            clean(e.key, sizeof(e.key));
            e.used = false;
        }
    }
}

void hexOf(const uint8_t* b, size_t n, char* out) {
    static const char* h = "0123456789abcdef";
    for (size_t i = 0; i < n; i++) {
        out[2 * i] = h[b[i] >> 4];
        out[2 * i + 1] = h[b[i] & 15];
    }
    out[2 * n] = '\0';
}

bool parseHex(const char* s, uint8_t* out, size_t n) {
    for (size_t i = 0; i < n; i++) {
        uint8_t v = 0;
        for (int k = 0; k < 2; k++) {
            char c = s[2 * i + k];
            v <<= 4;
            if (c >= '0' && c <= '9') v |= c - '0';
            else if (c >= 'a' && c <= 'f') v |= c - 'a' + 10;
            else if (c >= 'A' && c <= 'F') v |= c - 'A' + 10;
            else return false;
        }
        out[i] = v;
    }
    return s[2 * n] == '\0' || s[2 * n] == ' ';
}

// --- replies ---------------------------------------------------------------

// Lan: UDP 5002. Req: the request came in an ezOS REQ datagram
// (companion.cpp); the reply goes back as its RESPONSE through `reqSend`.
enum class Via { Lan, Req };

struct Reply {
    Via via;
    IPAddress ip;
    uint16_t port;
    ReqReplyFn reqSend = nullptr;
    void* reqCtx = nullptr;
    // Req only: the requester reassembles multi-part RESPONSEs, so the
    // reply may be as large as over the LAN (companion.cpp splits it).
    bool multi = false;
};

// Sealed replies of recent requests, resent for a duplicate (same admin
// and counter) that arrives over the other transport or asks for missing
// parts again. See ReplyCache in admin_proto.h.
ezadmin::ReplyCache g_replyCache;
// The frame sendResponse() sealed last, for g_replyCache.
const uint8_t* g_lastFrame = nullptr;
size_t g_lastFrameLen = 0;

void sendRaw(const Reply& r, const uint8_t* buf, size_t len) {
    if (r.via == Via::Lan) {
        g_udp.beginPacket(r.ip, r.port);
        g_udp.write(buf, len);
        g_udp.endPacket();
        return;
    }
    if (r.reqSend) r.reqSend(buf, len, r.reqCtx);
}

// Largest reply body for a transport. The plaintext is [status:1][body], and
// it must fit both the frame (mesh) and the kMaxPlain plaintext buffers
// (LAN, whose frame limit is larger than kMaxPlain).
size_t maxReplyBody(const Reply& r) {
    return r.via != Via::Lan && !r.multi ? ezadmin::kMeshMaxFrame - ezadmin::kRespOverhead - 1
                                         : ezadmin::kMaxPlain - 1;
}

size_t maxFrame(const Reply& r) {
    return r.via != Via::Lan && !r.multi ? ezadmin::kMeshMaxFrame : ezadmin::kMaxFrame;
}

void sendResponse(const Reply& r, const uint8_t key[16], const uint8_t adminId[8],
                  uint64_t counter, uint8_t status, const uint8_t* body, size_t bodyLen) {
    size_t maxBody = maxReplyBody(r);
    static const char kTooBig[] = "reply too large for the mesh; use the LAN";
    if (bodyLen > maxBody) {
        status = ezadmin::kStErr;
        body = (const uint8_t*)kTooBig;
        bodyLen = sizeof(kTooBig) - 1;
    }
    static uint8_t plain[ezadmin::kMaxPlain];
    plain[0] = status;
    memcpy(plain + 1, body, bodyLen);
    uint8_t nonce[ezadmin::kNonceLen];
    esp_fill_random(nonce, sizeof(nonce));
    static uint8_t out[ezadmin::kMaxFrame];
    size_t n = ezadmin::sealResponse(kCrypto, key, adminId, selfPub(), counter, nonce, plain,
                                     1 + bodyLen, out, maxFrame(r));
    g_lastFrame = n ? out : nullptr;
    g_lastFrameLen = n;
    if (n) sendRaw(r, out, n);
}

// Keeps the reply just sent for a repeat of this request.
void rememberReply(const uint8_t adminId[8], uint64_t counter) {
    if (g_lastFrame) g_replyCache.put(adminId, counter, g_lastFrame, g_lastFrameLen, millis());
}

// A request whose counter was already accepted: if it is a repeat of a
// recent request, send the same sealed reply again (it may have been lost,
// or gone to the other transport) and return true.
bool resendCached(const Reply& r, const uint8_t key[16], const uint8_t adminId[8],
                  uint64_t counter) {
    size_t len = 0;
    const uint8_t* f = g_replyCache.find(adminId, counter, millis(), len);
    if (!f) return false;
    if (len <= maxFrame(r)) {
        sendRaw(r, f, len);
    } else {
        static const char kTooBig[] = "reply too large for the mesh; use the LAN";
        sendResponse(r, key, adminId, counter, ezadmin::kStErr, (const uint8_t*)kTooBig,
                     sizeof(kTooBig) - 1);
    }
    return true;
}

void sendText(const Reply& r, const uint8_t key[16], const uint8_t adminId[8], uint64_t counter,
              uint8_t status, const String& text) {
    sendResponse(r, key, adminId, counter, status, (const uint8_t*)text.c_str(), text.length());
}

void sendInfo(const Reply& r) {
    uint8_t out[4 + 32 + 2 + MAX_NODE_NAME];
    out[0] = ezadmin::kMagic0;
    out[1] = ezadmin::kMagic1;
    out[2] = ezadmin::kVersion;
    out[3] = ezadmin::kTypeInfoResp;
    memcpy(out + 4, selfPub(), 32);
    uint8_t flags = 0;
    if (g_admins.paired()) flags |= ezadmin::kFlagPaired;
    if (windowOpen() || !g_admins.paired()) flags |= ezadmin::kFlagPairWindow;
    if (g_mesh->isRepeaterMode()) flags |= ezadmin::kFlagRepeat;
    if (mailbox::ownerAway()) flags |= ezadmin::kFlagAway;
    out[36] = flags;
    const char* name = g_mesh->getIdentity().getNodeName();
    size_t nl = strnlen(name, MAX_NODE_NAME);
    out[37] = (uint8_t)nl;
    memcpy(out + 38, name, nl);
    sendRaw(r, out, 38 + nl);
}

// --- commands --------------------------------------------------------------

String adminsText() {
    String s;
    for (size_t i = 0; i < g_admins.count(); i++) {
        char id[17];
        hexOf(g_admins.at(i).pub, 8, id);
        if (i) s += ' ';
        // The primary owner (whose DMs the mailbox keeps) is listed as
        // "primary", other owners as "owner".
        const ezadmin::AdminEntry& e = g_admins.at(i);
        s += &e == g_admins.owner() ? "primary:"
             : e.role == ezadmin::kRoleOwner ? "owner:" : "admin:";
        s += id;
    }
    return s.length() ? s : String("none");
}

// Runs one command line. Returns the status; text or binary goes to body.
uint8_t execute(const char* line, const ezadmin::AdminEntry& who, Via via, uint8_t* body,
                size_t cap, size_t& bodyLen) {
    bodyLen = 0;
    auto text = [&](const String& t) {
        bodyLen = t.length() < cap ? t.length() : cap;
        memcpy(body, t.c_str(), bodyLen);
    };
    const bool owner = who.role == ezadmin::kRoleOwner;
    String cmd;
    const char* args = line;
    while (*args == ' ') args++;
    while (*args && *args != ' ') cmd += *args++;
    while (*args == ' ') args++;
    String a = args;
    a.trim();

    if (cmd == "status") { text(homecfg::statusText()); return ezadmin::kStOk; }
    if (cmd == "batt") {
        String reply;
        bool ok = battery::handleCommand(a, owner, reply);
        text(reply);
        return ok ? ezadmin::kStOk : (reply == "owner only" ? ezadmin::kStDenied : ezadmin::kStErr);
    }
    if (cmd == "power") {
        String reply;
        bool ok = true;
        if (!homepower::handleCommand(a, owner, reply, ok)) ok = keepalive::handleCommand(a, owner, reply);
        text(reply);
        return ok ? ezadmin::kStOk : (reply == "owner only" ? ezadmin::kStDenied : ezadmin::kStErr);
    }
    if (cmd == "version") { text(String("fw=") + homecfg::firmwareVersion()); return ezadmin::kStOk; }
    if (cmd == "pair") { text("already paired"); return ezadmin::kStOk; }
    if (cmd == "admins") { text(adminsText()); return ezadmin::kStOk; }
    if (cmd == "region") {
        String reply;
        bool ok = true;
        homecfg::regionCommand(args, owner, reply, ok);
        text(reply);
        return ok ? ezadmin::kStOk : (reply == "owner only" ? ezadmin::kStDenied : ezadmin::kStErr);
    }
    if (cmd == "loc") {
        String reply;
        bool ok = true;
        homecfg::locCommand(args, owner, reply, ok);
        text(reply);
        return ok ? ezadmin::kStOk : (reply == "owner only" ? ezadmin::kStDenied : ezadmin::kStErr);
    }
    if (cmd == "name") {
        if (!owner) { text("owner only"); return ezadmin::kStDenied; }
        if (!homecfg::setNodeName(a)) { text("name must be 1..16 ASCII chars"); return ezadmin::kStErr; }
        text("name=" + a);
        return ezadmin::kStOk;
    }
    if (cmd == "txpower") {
        if (!owner) { text("owner only"); return ezadmin::kStDenied; }
        int dbm = a.toInt();
        if (a.length() == 0 || !homecfg::setTxPower(dbm)) { text("txpower must be -9..22"); return ezadmin::kStErr; }
        text("txpower=" + String(dbm));
        return ezadmin::kStOk;
    }
    if (cmd == "rfmute" || cmd == "repeat") {
        if (cmd == "rfmute" && !owner) { text("owner only"); return ezadmin::kStDenied; }
        if (a != "on" && a != "off") { text("usage: " + cmd + " on|off"); return ezadmin::kStErr; }
        bool ok = cmd == "rfmute" ? homecfg::setRfMute(a == "on") : homecfg::setRepeat(a == "on");
        text(cmd + "=" + a);
        return ok ? ezadmin::kStOk : ezadmin::kStErr;
    }
    if (cmd == "link") {
        if (!owner) { text("owner only"); return ezadmin::kStDenied; }
        if (a.length() == 0) { text(meshlink::statusText()); return ezadmin::kStOk; }
        // Sub-commands are shorter than the minimum secret length (8).
        if (a.startsWith("mesh ") || a.startsWith("lanoff ")) {
            bool mesh = a.startsWith("mesh ");
            String v = a.substring(mesh ? 5 : 7);
            v.trim();
            if (v != "on" && v != "off") { text("usage: link mesh|lanoff on|off"); return ezadmin::kStErr; }
            bool ok = true;
            if (mesh) ok = meshlink::setEnabled(v == "on");
            else lanlink::setLanOff(v == "on");
            text(ok ? meshlink::statusText() : String("could not save"));
            return ok ? ezadmin::kStOk : ezadmin::kStErr;
        }
        bool ok = homecfg::setLinkSecret(a == "off" ? String() : a);
        a = String();
        text(ok ? "link updated" : "secret must be at least 8 chars");
        return ok ? ezadmin::kStOk : ezadmin::kStErr;
    }
    if (cmd == "companion") {
        if (!owner) { text("owner only"); return ezadmin::kStDenied; }
        if (a != "on" && a != "off") {
            text(String("companion=") + (companion::enabled() ? "on" : "off"));
            return a.length() ? ezadmin::kStErr : ezadmin::kStOk;
        }
        bool ok = companion::setEnabled(a == "on");
        text(ok ? "companion=" + a : String("could not save"));
        return ok ? ezadmin::kStOk : ezadmin::kStErr;
    }
    if (cmd == "reboot") {
        if (!owner) { text("owner only"); return ezadmin::kStDenied; }
        g_rebootAt = millis() + 500;
        if (g_rebootAt == 0) g_rebootAt = 1;
        text("rebooting");
        return ezadmin::kStOk;
    }
    if (cmd == "unpair") {
        if (!owner) { text("owner only"); return ezadmin::kStDenied; }
        g_admins.clear();
        saveAdmins();
        mailbox::ownerChanged();
        Serial.println("admin unpaired by owner");
        text("unpaired");
        return ezadmin::kStOk;
    }
    if (cmd == "admin") {
        if (!owner) { text("owner only"); return ezadmin::kStDenied; }
        String sub;
        const char* p = args;
        while (*p && *p != ' ') sub += *p++;
        while (*p == ' ') p++;
        // Remembered so a change of primary owner (which decides whose
        // DMs the mailbox keeps) resets the mailbox.
        uint8_t primaryBefore[32] = {};
        if (const uint8_t* o = ownerPub()) memcpy(primaryBefore, o, 32);
        auto finish = [&]() -> uint8_t {
            if (!saveAdmins()) { text("storage error"); return ezadmin::kStErr; }
            const uint8_t* o = ownerPub();
            if (!o || memcmp(o, primaryBefore, 32) != 0) mailbox::ownerChanged();
            text(adminsText());
            return ezadmin::kStOk;
        };
        if (sub == "add") {
            uint8_t pub[32];
            if (!parseHex(p, pub, 32)) {
                text("usage: admin add <64 hex> [owner|admin]");
                return ezadmin::kStErr;
            }
            p += 64;
            while (*p == ' ') p++;
            uint8_t role = ezadmin::kRoleAdmin;
            if (strcmp(p, "owner") == 0) role = ezadmin::kRoleOwner;
            else if (*p && strcmp(p, "admin") != 0) {
                text("usage: admin add <64 hex> [owner|admin]");
                return ezadmin::kStErr;
            }
            if (g_admins.findByPub(pub)) { text("already listed; use admin role"); return ezadmin::kStErr; }
            if (!g_admins.add(pub, role)) { text("admin list full"); return ezadmin::kStErr; }
            return finish();
        }
        uint8_t id[8];
        bool haveId = parseHex(p, id, 8);
        ezadmin::AdminEntry* target = haveId ? g_admins.findById(id) : nullptr;
        if (sub == "del") {
            if (!haveId) { text("usage: admin del <16 hex id>"); return ezadmin::kStErr; }
            if (!target) { text("no such admin"); return ezadmin::kStErr; }
            if (!g_admins.removeById(id)) { text("can't remove the last owner"); return ezadmin::kStErr; }
            return finish();
        }
        if (sub == "role") {
            const char* r = p + 16;
            while (*r == ' ') r++;
            uint8_t role = strcmp(r, "owner") == 0 ? ezadmin::kRoleOwner
                         : strcmp(r, "admin") == 0 ? ezadmin::kRoleAdmin : 0;
            if (!haveId || !role) { text("usage: admin role <16 hex id> owner|admin"); return ezadmin::kStErr; }
            if (!target) { text("no such admin"); return ezadmin::kStErr; }
            if (!g_admins.setRole(id, role)) { text("can't demote the last owner"); return ezadmin::kStErr; }
            return finish();
        }
        if (sub == "primary") {
            if (!haveId) { text("usage: admin primary <16 hex id>"); return ezadmin::kStErr; }
            if (!target) { text("no such admin"); return ezadmin::kStErr; }
            if (!g_admins.makePrimary(id)) { text("only an owner can be primary"); return ezadmin::kStErr; }
            return finish();
        }
        text("usage: admin add|del|role|primary");
        return ezadmin::kStErr;
    }
    {
        String reply;
        bool ok = true;
        if (homespam::handleCommand(cmd, args, owner, reply, ok) ||
                lanlog::handleCommand(cmd, args, owner, reply, ok) ||
                idents::handleCommand(cmd, args, owner, reply, ok) ||
                lanapi_srv::handleCommand(cmd, args, owner, reply, ok) ||
                companion::handleChanCommand(cmd, args, owner, reply, ok)) {
            text(reply);
            return ok ? ezadmin::kStOk : (reply == "owner only" ? ezadmin::kStDenied : ezadmin::kStErr);
        }
    }
    uint8_t st;
    const uint8_t* primaryPub = ownerPub();
    const bool primary = owner && primaryPub && memcmp(who.pub, primaryPub, 32) == 0;
    if (mailbox::handleCommand(cmd, args, owner, primary, cap, st, body, bodyLen)) return st;
    if (homeota::handleCommand(cmd, args, owner, cap, st, body, bodyLen)) return st;
    if (feeds::handleCommand(cmd, args, owner, cap, st, body, bodyLen)) return st;
    (void)via;
    text("unknown command");
    return ezadmin::kStErr;
}

void handleRequest(const uint8_t* buf, size_t len, const Reply& r) {
    ezadmin::Request req;
    if (!ezadmin::parseRequestHeader(buf, len, req)) return;
    if (memcmp(req.to, selfPub(), ezadmin::kNodeIdLen) != 0) return;

    static uint8_t plain[ezadmin::kMaxFrame];
    size_t plainLen = 0;
    uint8_t key[16];

    if (req.type == ezadmin::kTypePairReq) {
        ezadmin::AdminEntry* known = g_admins.findByPub(req.fromPub);
        bool isPending = g_pending.active && memcmp(g_pending.pub, req.fromPub, 32) == 0;
        // Requests that cannot lead anywhere are answered (or dropped) before
        // any key agreement, under the shared rate limit.
        if (!known && !isPending && !takeToken()) return;
        if (!keyFor(req.fromPub, key) ||
            !ezadmin::openRequest(kCrypto, key, buf, len, plain, plainLen)) {
            g_rejected++;
            return;
        }
        plain[plainLen] = '\0';
        // Possession of the key is proven; now decide on pairing.
        if (known) {
            if (!ezadmin::AdminList::acceptCounter(*known, req.counter)) {
                if (resendCached(r, key, req.from, req.counter)) return;
                uint8_t last[8];
                for (int i = 0; i < 8; i++) last[i] = (uint8_t)(known->counter >> (8 * i));
                sendResponse(r, key, req.from, req.counter, ezadmin::kStReplay, last, 8);
                return;
            }
            bool owner = known->role == ezadmin::kRoleOwner;
            if (!saveAdmins()) {
                sendText(r, key, req.from, req.counter, ezadmin::kStErr, "storage error");
                return;
            }
            bool primary = owner && known == g_admins.owner();
            if (primary) mailbox::noteOwnerSeen();
            sendText(r, key, req.from, req.counter, ezadmin::kStOk,
                     primary ? "paired owner"
                     : owner ? "paired owner (not primary)" : "paired admin");
            rememberReply(req.from, req.counter);
            return;
        }
        if (g_admins.paired() && !windowOpen() && !isPending) {
            sendText(r, key, req.from, req.counter, ezadmin::kStDenied,
                     "pairing closed: press PRG on the node or run `pair`");
            return;
        }
        if (g_pending.active && !isPending && (int32_t)(g_pending.expires - millis()) > 0) {
            sendText(r, key, req.from, req.counter, ezadmin::kStDenied,
                     "another pairing is pending");
            return;
        }
        const char* line = (const char*)plain;
        if (strncmp(line, "pair c ", 7) == 0) {
            uint8_t commit[32];
            if (!parseHex(line + 7, commit, 32)) {
                sendText(r, key, req.from, req.counter, ezadmin::kStErr, "bad commit");
                return;
            }
            // A new commit (first request, or the client restarted its
            // attempt) draws a fresh node nonce; a repeat gets the same one.
            if (!isPending || memcmp(g_pending.commit, commit, 32) != 0) {
                g_pending.active = true;
                g_pending.revealed = false;
                memcpy(g_pending.pub, req.fromPub, 32);
                memcpy(g_pending.commit, commit, 32);
                esp_fill_random(g_pending.nodeNonce, sizeof(g_pending.nodeNonce));
                g_pending.code = 0;
                g_pending.expires = millis() + kPendingMs;
            }
            char nn[2 * ezadmin::kPairNonceLen + 1];
            hexOf(g_pending.nodeNonce, ezadmin::kPairNonceLen, nn);
            sendText(r, key, req.from, req.counter, ezadmin::kStPending, String("n ") + nn);
            return;
        }
        if (strncmp(line, "pair r ", 7) == 0 && isPending) {
            uint8_t nc[ezadmin::kPairNonceLen];
            uint8_t check[32];
            if (!parseHex(line + 7, nc, sizeof(nc)) || !ezadmin::pairCommit(kCrypto, nc, check) ||
                memcmp(check, g_pending.commit, 32) != 0) {
                g_pending.active = false;  // a wrong reveal ends the attempt
                sendText(r, key, req.from, req.counter, ezadmin::kStErr,
                         "pairing nonce does not match its commit");
                return;
            }
            if (!g_pending.revealed) {
                g_pending.revealed = true;
                g_pending.code = ezadmin::confirmCode(kCrypto, selfPub(), req.fromPub,
                                                      g_pending.nodeNonce, nc);
                char id[17];
                hexOf(req.fromPub, 8, id);
                Serial.printf("pair request from %s code %06lu: press PRG or `pair ok` to accept\n",
                              id, (unsigned long)g_pending.code);
            }
            char code[8];
            snprintf(code, sizeof(code), "%06lu", (unsigned long)g_pending.code);
            sendText(r, key, req.from, req.counter, ezadmin::kStPending, code);
            return;
        }
        sendText(r, key, req.from, req.counter, ezadmin::kStErr,
                 strncmp(line, "pair r ", 7) == 0
                     ? "pairing attempt expired; start again"
                     : "pairing needs a newer client (commit-then-reveal)");
        return;
    }

    ezadmin::AdminEntry* who = g_admins.findById(req.from);
    if (!who || !keyFor(who->pub, key) ||
        !ezadmin::openRequest(kCrypto, key, buf, len, plain, plainLen)) {
        g_rejected++;
        return;
    }
    if (!ezadmin::AdminList::acceptCounter(*who, req.counter)) {
        if (resendCached(r, key, req.from, req.counter)) return;
        uint8_t last[8];
        for (int i = 0; i < 8; i++) last[i] = (uint8_t)(who->counter >> (8 * i));
        sendResponse(r, key, req.from, req.counter, ezadmin::kStReplay, last, 8);
        return;
    }
    ezadmin::AdminEntry snapshot = *who;  // `who` may move if the list changes
    // The counter must be on flash before the command runs, or a reboot
    // would make this request replayable.
    if (!saveAdmins()) {
        static const char kErr[] = "storage error";
        sendResponse(r, key, req.from, req.counter, ezadmin::kStErr, (const uint8_t*)kErr,
                     sizeof(kErr) - 1);
        return;
    }
    const bool primary = who == g_admins.owner();
    if (primary) mailbox::noteOwnerSeen();

    plain[plainLen] = '\0';
    for (size_t i = 0; i < plainLen; i++) {
        if (plain[i] < 0x20 || plain[i] > 0x7E) plain[i] = ' ';
    }
    size_t cap = maxReplyBody(r);
    static uint8_t body[ezadmin::kMaxPlain];
    size_t bodyLen = 0;
    uint8_t st = execute((const char*)plain, snapshot, r.via, body, cap, bodyLen);
    clean(plain, plainLen);  // may have held a link secret
    sendResponse(r, key, req.from, req.counter, st, body, bodyLen);
    rememberReply(req.from, req.counter);
}

void handleFrame(const uint8_t* buf, size_t len, const Reply& r) {
    uint8_t t = ezadmin::frameType(buf, len);
    if (t == ezadmin::kTypeInfoReq) {
        if (takeToken()) sendInfo(r);
    }
    else if (t == ezadmin::kTypeReq || t == ezadmin::kTypePairReq) handleRequest(buf, len, r);
}

void pollButton() {
    bool down = digitalRead(kButtonPin) == LOW;
    uint32_t now = millis();
    if (down == g_btnLast) return;
    if (now - g_btnChanged < kDebounceMs) return;
    g_btnChanged = now;
    g_btnLast = down;
    if (!down) return;  // act on press
    if (g_pending.active && g_pending.revealed) {
        confirmPending();
    } else if (g_pending.active) {
        Serial.println("pairing request has no code yet; waiting for the client");
    } else {
        openPairWindow();
        Serial.println("pairing window open for 120 s (PRG)");
    }
}

}  // namespace

void begin(MeshCore* mesh) {
    g_mesh = mesh;
    pinMode(kButtonPin, INPUT_PULLUP);
    loadAdmins();
    Serial.printf("admin %s (%u key%s)\n", g_admins.paired() ? "paired" : "unpaired",
                  (unsigned)g_admins.count(), g_admins.count() == 1 ? "" : "s");
}

void loop() {
    pollButton();
    uint32_t now = millis();
    if (g_pending.active && (int32_t)(g_pending.expires - now) <= 0) {
        g_pending.active = false;
        Serial.println("pairing request expired");
    }
    if (g_windowUntil && (int32_t)(g_windowUntil - now) <= 0) g_windowUntil = 0;
    if (g_rebootAt && (int32_t)(g_rebootAt - now) <= 0) {
        Serial.println("rebooting (admin)");
        delay(50);
        ESP.restart();
    }
    if (!g_mesh || WiFi.status() != WL_CONNECTED) return;
    if (!g_udpStarted) {
        g_udp.begin(kUdpPort);
        g_udpStarted = true;
        Serial.printf("admin listening udp=%u\n", (unsigned)kUdpPort);
    }
    static uint8_t buf[ezadmin::kMaxFrame + 1];
    for (int budget = 4; budget > 0; budget--) {
        int size = g_udp.parsePacket();
        if (size <= 0) break;
        Reply r{Via::Lan, g_udp.remoteIP(), g_udp.remotePort()};
        int n = g_udp.read(buf, sizeof(buf));
        if (n <= 0 || n != size) continue;
        handleFrame(buf, (size_t)n, r);
    }
}

bool onReqFrame(const uint8_t* frame, size_t len, ReqReplyFn send, void* ctx, bool multi) {
    uint8_t t = ezadmin::frameType(frame, len);
    if (t == 0 || t == ezadmin::kTypeInfoResp || t == ezadmin::kTypeResp) return false;
    if (t != ezadmin::kTypeInfoReq &&
        (len < 8 || memcmp(frame + 4, selfPub(), ezadmin::kNodeIdLen) != 0)) {
        return false;
    }
    Reply r{Via::Req, IPAddress(), 0, send, ctx, multi};
    handleFrame(frame, len, r);
    return true;
}

bool paired() { return g_admins.paired(); }
size_t adminCount() { return g_admins.count(); }
const uint8_t* adminPubAt(size_t i) { return i < g_admins.count() ? g_admins.at(i).pub : nullptr; }
const uint8_t* ownerPub() {
    const ezadmin::AdminEntry* o = g_admins.owner();
    return o ? o->pub : nullptr;
}
bool pairWindowOpen() { return windowOpen(); }
long pendingCode() { return g_pending.active && g_pending.revealed ? (long)g_pending.code : -1; }

void openPairWindow() {
    g_windowUntil = millis() + kPairWindowMs;
    if (g_windowUntil == 0) g_windowUntil = 1;
}

bool confirmPending() {
    if (!g_pending.active || !g_pending.revealed) return false;
    bool first = !g_admins.paired();
    uint8_t role = first ? ezadmin::kRoleOwner : ezadmin::kRoleAdmin;
    if (!g_admins.add(g_pending.pub, role) || !saveAdmins()) {
        Serial.println("pairing failed: admin list full or NVS error");
        g_pending.active = false;
        return false;
    }
    char id[17];
    hexOf(g_pending.pub, 8, id);
    Serial.printf("paired %s as %s\n", id, first ? "owner" : "admin");
    g_pending.active = false;
    g_windowUntil = 0;
    if (first) mailbox::ownerChanged();
    return true;
}

void rejectPending() { g_pending.active = false; }

void unpairAll() {
    g_admins.clear();
    saveAdmins();
    g_pending.active = false;
    mailbox::ownerChanged();
}

void printAdmins() {
    Serial.printf("admins %s rejected=%lu window=%s\n", adminsText().c_str(),
                  (unsigned long)g_rejected, windowOpen() ? "open" : "closed");
    if (g_pending.active && g_pending.revealed) {
        Serial.printf("pending pair code %06lu\n", (unsigned long)g_pending.code);
    }
}

bool isAdmin(const uint8_t pub[32]) { return g_admins.findByPub(pub) != nullptr; }

}  // namespace homeadmin
