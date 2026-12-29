// MeshCore companion protocol subset for the home node. See companion.h
// for the transport framing. Wire formats follow upstream
// examples/companion_radio/MyMesh.cpp and src/helpers/BaseChatMesh.cpp.
//
// Supported commands (everything else answers ERR UNSUPPORTED_CMD):
//   1  APP_START            -> SELF_INFO
//   2  SEND_TXT_MSG         plain text only -> SENT, later PUSH SEND_CONFIRMED
//   3  SEND_CHANNEL_TXT_MSG -> OK
//   4  GET_CONTACTS         contacts = heard nodes with a public key
//   5  GET_DEVICE_TIME / 6 SET_DEVICE_TIME
//   7  SEND_SELF_ADVERT     flood (arg 1) or zero-hop (no arg / 0)
//   8  SET_ADVERT_NAME
//   10 SYNC_NEXT_MESSAGE
//   13 RESET_PATH
//   20 GET_BATT_AND_STORAGE (battery mV from battery.h, 0 without a reading;
//      storage is reported as 0)
//   22 DEVICE_QUERY
//   30 GET_CONTACT_BY_KEY
//   31 GET_CHANNEL / 32 SET_CHANNEL (128-bit secrets only)
// Pushes: ADVERT (0x80), PATH_UPDATED (0x81), SEND_CONFIRMED (0x82),
// MSG_WAITING (0x83).

#include "companion.h"
#include "battery.h"

#include <Arduino.h>
#include <Preferences.h>
#include <WiFi.h>
#include <sys/time.h>
#include <time.h>

#include <cctype>
#include <cmath>
#include <cstring>
#include <deque>
#include <vector>

#include "../mesh/companion_proto.h"
#include "../mesh/datagram.h"
#include "../mesh/meshcore.h"
#include "../mesh/spam_filter.h"
#include "../util/ez_crypto.h"
#include "admin.h"
#include "dm_crypto.h"
#include "idents.h"
#include "lan_api_proto.h"
#include "lan_log.h"
#include "home_config.h"
#include "mailbox.h"
#include "mesh_link.h"
#include "path_return.h"
#include "req_sender.h"
#include "sigt_proto.h"

namespace companion {
namespace {

// Unix time before which the clock counts as unset (2020-09-13).
constexpr time_t kClockValidAfter = 1600000000;
// Largest correction a companion client may apply to a valid clock.
constexpr long kMaxClockNudgeS = 300;

using namespace companion_proto;

constexpr uint8_t kMaxChannels = 8;
constexpr uint8_t kMaxContactsReported = 64;
constexpr size_t kOfflineQueueMax = 32;
constexpr size_t kUpstreamPathSize = kPathSize;

// Default channel 0: the MeshCore public channel PSK
// ("izOH6cXN6mrJ5e26oRXNcg==").
const uint8_t kPublicPsk[16] = {0x8b, 0x33, 0x87, 0xe9, 0xc5, 0xcd, 0xea, 0x6a,
                                0xc9, 0xe5, 0xed, 0xba, 0xa1, 0x15, 0xcd, 0x72};

struct Channel {
    bool used = false;
    char name[32] = {};
    uint8_t secret[16] = {};
    uint8_t hash = 0;  // sha256(secret)[0], the on-air channel id
};

// Per-contact state the mesh stack doesn't keep: the cached ECDH secret
// and the learned DIRECT return path.
struct PeerState {
    uint8_t pub[32];
    uint32_t lastUsedMs = 0;  // for evicting the least recently used entry
    uint8_t secret[32];
    bool hasSecret = false;
    uint8_t outPathLenByte = kOutPathUnknown;  // upstream path_len encoding
    uint8_t outPath[kUpstreamPathSize] = {};
    sigt::PeerRate sigtRate;  // last signal-test replies, for rate limiting
};

struct QueuedFrame {
    uint16_t len;
    uint8_t data[kMaxFrame];
};

struct ExpectedAck {
    bool used = false;
    uint32_t ack = 0;
    uint32_t sentAt = 0;
};

MeshCore* g_mesh = nullptr;
WiFiServer g_server(kTcpPort);
bool g_serverStarted = false;
WiFiClient g_client;

// Receive-side frame parser state.
enum class RxState { WaitStart, Len0, Len1, Body };
RxState g_rxState = RxState::WaitStart;
uint16_t g_rxExpect = 0;
uint16_t g_rxLen = 0;
uint8_t g_rxBuf[kMaxFrame + 1];
bool g_rxDiscard = false;

Channel g_channels[kMaxChannels];
std::vector<PeerState> g_peers;
std::deque<QueuedFrame> g_offline;
ExpectedAck g_acks[8];
size_t g_nextAck = 0;

// ---------------------------------------------------------------------------
// Framing

void writeFrame(const uint8_t* data, size_t len) {
    if (!g_client || !g_client.connected() || len > kMaxFrame) return;
    uint8_t buf[3 + kMaxFrame];
    buf[0] = '>';
    buf[1] = (uint8_t)(len & 0xFF);
    buf[2] = (uint8_t)(len >> 8);
    memcpy(buf + 3, data, len);
    // A client that stopped reading must not stall the mesh loop: a short
    // write means its socket buffer is full, so drop it.
    if (g_client.write(buf, 3 + len) != 3 + len) {
        Serial.println("companion client not reading; dropped");
        g_client.stop();
    }
}

void writeOk() {
    uint8_t b[1];
    writeFrame(b, encodeOk(b));
}

void writeErr(uint8_t code) {
    uint8_t b[2];
    writeFrame(b, encodeErr(code, b));
}

void queueOffline(const uint8_t* frame, size_t len) {
    if (g_offline.size() >= kOfflineQueueMax) {
        g_offline.pop_front();  // keep the newest messages
    }
    QueuedFrame q;
    q.len = (uint16_t)len;
    memcpy(q.data, frame, len);
    g_offline.push_back(q);
    uint8_t push = PUSH_MSG_WAITING;
    writeFrame(&push, 1);
}

using homedm::encryptThenMac;
using homedm::macThenDecrypt;

const uint8_t* selfPub() { return g_mesh->getIdentity().getPublicKey(); }
uint8_t selfHash() { return selfPub()[0]; }

// Peer state is per public key; the board has no PSRAM, so the table is
// capped and the least recently used entry is recycled in place (the
// vector never reallocates once it reached the cap).
constexpr size_t kMaxPeers = 64;

PeerState& peerFor(const uint8_t* pub) {
    uint32_t now = millis();
    for (auto& p : g_peers) {
        if (memcmp(p.pub, pub, 32) == 0) {
            p.lastUsedMs = now;
            return p;
        }
    }
    if (g_peers.size() >= kMaxPeers) {
        PeerState* lru = &g_peers[0];
        for (auto& p : g_peers) {
            if ((int32_t)(p.lastUsedMs - lru->lastUsedMs) < 0) lru = &p;
        }
        memset(lru->secret, 0, sizeof(lru->secret));
        *lru = PeerState();
        memcpy(lru->pub, pub, 32);
        lru->lastUsedMs = now;
        return *lru;
    }
    PeerState p;
    memcpy(p.pub, pub, 32);
    p.lastUsedMs = now;
    g_peers.push_back(p);
    return g_peers.back();
}

const uint8_t* secretFor(PeerState& p) {
    if (!p.hasSecret) {
        p.hasSecret = g_mesh->getIdentity().calcSharedSecret(p.pub, p.secret);
    }
    return p.hasSecret ? p.secret : nullptr;
}

// Upstream contact type codes match NodeRole for 1..3; sensors are 4.
uint32_t plainTs(const uint8_t* plain) {
    uint32_t ts;
    memcpy(&ts, plain, 4);
    return ts;
}

uint8_t contactType(const NodeInfo& n) {
    switch (n.role) {
        case ROLE_REPEATER: return 2;
        case ROLE_ROUTER: return 3;
        case ROLE_SENSOR: return 4;
        default: return 1;
    }
}

void writeContact(uint8_t code, const NodeInfo& n) {
    PeerState& p = peerFor(n.publicKey);
    Contact c = {};
    memcpy(c.pub, n.publicKey, 32);
    c.type = contactType(n);
    c.outPathLen = p.outPathLenByte;
    memcpy(c.outPath, p.outPath, kPathSize);
    strncpy(c.name, n.name, sizeof(c.name) - 1);
    c.lastAdvert = n.advertTimestamp;
    c.latE6 = n.hasLocation ? (int32_t)(n.latitude * 1e6f) : 0;
    c.lonE6 = n.hasLocation ? (int32_t)(n.longitude * 1e6f) : 0;
    c.lastMod = n.advertTimestamp;
    uint8_t f[kMaxFrame];
    writeFrame(f, encodeContact(code, c, f));
}

const NodeInfo* findContactByPrefix(const uint8_t* prefix, size_t len) {
    for (const auto& n : g_mesh->getNodes()) {
        if (n.hasPublicKey && memcmp(n.publicKey, prefix, len) == 0) return &n;
    }
    return nullptr;
}

// ---------------------------------------------------------------------------
// Channels (NVS namespace "ezhome", keys ch0..ch7, 48-byte blobs)

void setChannelHash(Channel& c) {
    uint8_t digest[32];
    ezcrypto::sha256(c.secret, 16, digest);
    c.hash = digest[0];
}

// Hand every channel key to the spam filter, so the relay can read the
// sender of a GRP_TXT and apply the sender-name rules (spam_filter.h).
void syncSpamKeys() {
    spam::ChanKey keys[kMaxChannels];
    size_t n = 0;
    for (uint8_t i = 0; i < kMaxChannels; i++) {
        if (!g_channels[i].used) continue;
        keys[n].hash = g_channels[i].hash;
        memcpy(keys[n].key, g_channels[i].secret, 16);
        n++;
    }
    spam::instance().setChanKeys(keys, n);
}

void loadChannels() {
    Preferences prefs;
    bool open = prefs.begin("ezhome", true);
    for (uint8_t i = 0; i < kMaxChannels; i++) {
        char key[8];
        snprintf(key, sizeof(key), "ch%u", i);
        uint8_t blob[48];
        Channel& c = g_channels[i];
        if (open && prefs.getBytesLength(key) == sizeof(blob) &&
                prefs.getBytes(key, blob, sizeof(blob)) == sizeof(blob)) {
            memcpy(c.name, blob, 32);
            c.name[31] = '\0';
            memcpy(c.secret, blob + 32, 16);
            c.used = c.name[0] != '\0';
        } else if (i == 0) {
            strcpy(c.name, "Public");
            memcpy(c.secret, kPublicPsk, 16);
            c.used = true;
        }
        if (c.used) setChannelHash(c);
    }
    if (open) prefs.end();
    syncSpamKeys();
}

bool isPublicChannel(const Channel& c) { return memcmp(c.secret, kPublicPsk, 16) == 0; }

bool saveChannel(uint8_t idx) {
    Preferences prefs;
    if (!prefs.begin("ezhome", false)) return false;
    char key[8];
    snprintf(key, sizeof(key), "ch%u", idx);
    uint8_t blob[48];
    memcpy(blob, g_channels[idx].name, 32);
    memcpy(blob + 32, g_channels[idx].secret, 16);
    bool ok = prefs.putBytes(key, blob, sizeof(blob)) == sizeof(blob);
    prefs.end();
    syncSpamKeys();
    return ok;
}

// ---------------------------------------------------------------------------
// Outgoing mesh traffic


// Signal-test replies wait before going on air, plus up to 300 ms jitter:
// the pinging T-Deck only re-arms its receiver at its next mesh update after
// transmitting, so an immediate reply arrives while it is not listening.
// Replies to a flooded DM ping wait longer, until repeaters have
// re-broadcast the ping, or the two transmissions collide at the T-Deck.
struct DelayedPacket {
    bool used = false;
    uint32_t due = 0;
    MeshPacket pkt;
};
constexpr uint32_t kReplyDelayMs = 500;
constexpr uint32_t kFloodReplyDelayMs = 2500;
DelayedPacket g_delayed[4];
uint32_t g_deferMs = 0;  // nonzero while building a reply that must wait

bool sendOut(MeshPacket& pkt) {
    if (g_deferMs == 0) return g_mesh->sendLocal(pkt);
    for (auto& d : g_delayed) {
        if (d.used) continue;
        d.used = true;
        d.due = millis() + g_deferMs + esp_random() % 300;
        d.pkt = pkt;
        return true;
    }
    return false;  // queue full: drop rather than reply into a busy receiver
}

void flushDelayed() {
    uint32_t now = millis();
    for (auto& d : g_delayed) {
        if (d.used && (int32_t)(now - d.due) >= 0) {
            d.used = false;
            g_mesh->sendLocal(d.pkt);
        }
    }
}

// Route `pkt` DIRECT over the peer's learned path, or FLOOD if none.
bool sendToPeer(MeshPacket& pkt, const PeerState& p, uint8_t payloadType) {
    if (p.outPathLenByte != kOutPathUnknown) {
        uint8_t hs = (p.outPathLenByte >> 6) + 1;
        uint8_t hops = p.outPathLenByte & 0x3F;
        pkt.header = makeHeader(RouteType::DIRECT, payloadType);
        pkt.pathHashSize = hs;
        pkt.pathLen = hops * hs;
        memcpy(pkt.path, p.outPath, pkt.pathLen);
    } else {
        pkt.header = makeHeader(RouteType::FLOOD, payloadType);
    }
    return sendOut(pkt);
}

// Reply to a flood-routed datagram with a PATH packet that tells the sender
// how to reach us DIRECT, optionally carrying an ACK (upstream
// createPathReturn).
bool sendPathReturn(PeerState& p, const ParsedPacket& in, uint8_t extraType,
                    const uint8_t* extra, size_t extraLen, bool direct) {
    const uint8_t* secret = secretFor(p);
    if (!secret) return false;
    uint8_t data[MAX_PACKET_PAYLOAD];
    // Size the reply before writing it: the incoming path length is chosen
    // by the network, and the extra payload can be close to the limit.
    if (!home_path::pathReturnFits(in.pathLen, extraLen > 0 ? extraLen : 4)) return false;
    size_t n = 0;
    data[n++] = encodePathLen(in.pathLen, in.pathHashSize);
    memcpy(data + n, in.path, in.pathLen); n += in.pathLen;
    if (extraLen > 0) {
        data[n++] = extraType;
        memcpy(data + n, extra, extraLen); n += extraLen;
    } else {
        data[n++] = 0xFF;  // dummy type + random blob keeps the packet hash unique
        uint32_t r = esp_random();
        memcpy(data + n, &r, 4); n += 4;
    }
    MeshPacket pkt;
    pkt.clear();
    pkt.payload[0] = p.pub[0];
    pkt.payload[1] = selfHash();
    size_t enc = encryptThenMac(secret, data, n, pkt.payload + 2);
    if (enc == 0) return false;
    pkt.payloadLen = 2 + enc;
    if (direct) return sendToPeer(pkt, p, PayloadType::PATH);
    pkt.header = makeHeader(RouteType::FLOOD, PayloadType::PATH);
    return sendOut(pkt);
}

void sendAck(PeerState& p, const ParsedPacket& in, uint32_t ack) {
    bool flood = in.routeType == RouteType::FLOOD || in.routeType == RouteType::TRANSPORT_FLOOD;
    if (flood) {
        sendPathReturn(p, in, PayloadType::ACK, (const uint8_t*)&ack, 4, false);
        return;
    }
    MeshPacket pkt;
    pkt.clear();
    memcpy(pkt.payload, &ack, 4);
    pkt.payloadLen = 4;
    sendToPeer(pkt, p, PayloadType::ACK);
}

void handleAck(uint32_t ack) {
    for (auto& e : g_acks) {
        if (e.used && e.ack == ack) {
            e.used = false;
            uint8_t f[9];
            writeFrame(f, encodeSendConfirmed(ack, millis() - e.sentAt, f));
            return;
        }
    }
}

// ---------------------------------------------------------------------------
// Incoming mesh traffic

// Try each known node whose hash matches src_hash until one decrypts.
// Returns the plaintext length, 0 if nothing matched.
size_t decryptFromPeer(const ParsedPacket& in, uint8_t* plain, const NodeInfo** fromOut) {
    if (in.payloadLen < 4 + 16 || in.payload[0] != selfHash()) return 0;
    uint8_t src = in.payload[1];
    for (const auto& n : g_mesh->getNodes()) {
        if (!n.hasPublicKey || n.publicKey[0] != src) continue;
        PeerState& p = peerFor(n.publicKey);
        const uint8_t* secret = secretFor(p);
        if (!secret) continue;
        size_t len = macThenDecrypt(secret, in.payload + 2, in.payloadLen - 2, plain);
        if (len > 0) {
            *fromOut = &n;
            return len;
        }
    }
    return 0;
}

// Decrypts a REQ addressed to us. Like decryptFromPeer, but also tries the
// admin keys (reqsender::candidates), so the owner's T-Deck is answered
// even when this node never heard its ADVERT. Writes the sender's pubkey
// to *pubOut.
size_t decryptReq(const ParsedPacket& in, uint8_t* plain, const uint8_t** pubOut) {
    if (in.payloadLen < 4 + 16 || in.payload[0] != selfHash()) return 0;
    constexpr size_t kMaxCand = 16;
    const uint8_t* nodes[kMaxCand];
    size_t nNodes = 0;
    for (const auto& n : g_mesh->getNodes()) {
        if (nNodes == kMaxCand) break;
        if (n.hasPublicKey && n.publicKey[0] == in.payload[1]) nodes[nNodes++] = n.publicKey;
    }
    const uint8_t* admins[8];
    size_t nAdmins = 0;
    for (size_t i = 0; i < homeadmin::adminCount() && nAdmins < 8; i++) {
        admins[nAdmins++] = homeadmin::adminPubAt(i);
    }
    const uint8_t* cand[kMaxCand + 8];
    size_t n = reqsender::candidates(in.payload[1], nodes, nNodes, admins, nAdmins, cand,
                                     sizeof(cand) / sizeof(cand[0]));
    for (size_t i = 0; i < n; i++) {
        PeerState& p = peerFor(cand[i]);
        const uint8_t* secret = secretFor(p);
        if (!secret) continue;
        size_t len = macThenDecrypt(secret, in.payload + 2, in.payloadLen - 2, plain);
        if (len > 0) {
            *pubOut = p.pub;
            return len;
        }
    }
    return 0;
}

// ---------------------------------------------------------------------------
// Signal-test responder (lua/services/signal_test.lua on the T-Deck), so a
// T-Deck can map coverage against this always-on node. Who is answered and
// how often is in sigt_proto.h. Each reply carries how this node heard the
// ping (RSSI, SNR x10, hops, and for flood pings the path).
//   DM:     https://ezme.sh/#sigt/v1?k=P&n=<nonce>
//        -> https://ezme.sh/#sigt/v1?k=R&n=<nonce>&r=<rssi>&s=<snr10>&h=<hops>
//   Direct: zero-hop ezOS REQ 0xE0, custom_packets frame [flags:1]["SIGT"][data]
//           data "P<nonce>" -> "R<nonce>;<rssi>;<snr10>;<hops>", zero-hop
//   Flood:  the same REQ arriving FLOOD -> reply REQ sent FLOOD (never along
//           a learned route, no PATH return), data adds ";<path>"

bool sendPlainText(const NodeInfo* to, uint32_t ts, uint8_t attempt, const uint8_t* text,
                   size_t textLen, uint32_t* ackOut, bool* floodOut, bool forceFlood = false);

constexpr char kSigtPing[] = "https://ezme.sh/#sigt/v1?k=P&n=";

bool sigtAllowed(const uint8_t* pub, bool flood) {
    bool admin = homeadmin::isAdmin(pub);
    bool contact = mailbox::isContactHash(pub[0]);
    if (!admin && !contact) return false;  // no peer slot for strangers
    PeerState& p = peerFor(pub);
    return sigt::allowed(p.sigtRate, admin, contact, flood, millis());
}

uint8_t hopsOf(const ParsedPacket& in) {
    uint8_t hs = in.pathHashSize ? in.pathHashSize : 1;
    return in.pathLen / hs;
}

bool isFloodRoute(const ParsedPacket& in) {
    return in.routeType == RouteType::FLOOD || in.routeType == RouteType::TRANSPORT_FLOOD;
}

uint32_t g_lastSigtTs = 0;

void sigtReplyDm(const NodeInfo* from, const ParsedPacket& in, const char* text, size_t len) {
    size_t pre = sizeof(kSigtPing) - 1;
    if (len <= pre || memcmp(text, kSigtPing, pre) != 0) return;
    char nonce[sigt::kMaxNonce + 1];
    // DM pings keep the direct / DM policy even though they arrive flooded:
    // they are the existing "does a DM get through" test.
    if (sigt::nonce(text + pre, len - pre, nonce) == 0 || !sigtAllowed(from->publicKey, false)) return;
    char reply[96];
    int n = snprintf(reply, sizeof(reply), "https://ezme.sh/#sigt/v1?k=R&n=%s&r=%d&s=%d&h=%u", nonce,
                     (int)lroundf(in.rssi), (int)lroundf(in.snr * 10), (unsigned)hopsOf(in));
    // The T-Deck's replay guard drops a timestamp at or below the last one
    // it accepted from us, so keep them strictly increasing.
    uint32_t ts = (uint32_t)time(nullptr);
    if (ts <= g_lastSigtTs) ts = g_lastSigtTs + 1;
    g_lastSigtTs = ts;
    // Flood like the ping, rather than along a learned route: this is the
    // "does it get through the mesh" half of the test.
    sendPlainText(from, ts, 0, (const uint8_t*)reply, (size_t)n, nullptr, nullptr, true);
}

// Formats the signal-test reply body for a ping body "P<nonce>" (see
// sigt_proto.h). Returns 0 when the ping is malformed or not answered.
int sigtReplyBody(const uint8_t* from, const ParsedPacket& in, const char* data, size_t dataLen,
                  char* body, size_t cap) {
    if (dataLen < 2 || data[0] != 'P') return 0;
    char nonce[sigt::kMaxNonce + 1];
    bool flood = isFloodRoute(in);
    if (sigt::nonce(data + 1, dataLen - 1, nonce) == 0 || !sigtAllowed(from, flood)) return 0;
    return (int)sigt::replyBody(nonce, (int)lroundf(in.rssi), (int)lroundf(in.snr * 10), hopsOf(in),
                                in.path, in.pathLen, in.pathHashSize, flood, body, cap);
}

// ---------------------------------------------------------------------------
// ezOS requests over MeshCore REQ / RESPONSE (src/mesh/datagram.h,
// lua/services/mesh_req.lua on the T-Deck).

// Seals `plain` into pkt's payload for peer p (header is set by the caller).
bool sealDatagram(PeerState& p, const uint8_t* plain, size_t n, MeshPacket& pkt) {
    const uint8_t* secret = secretFor(p);
    if (!secret) return false;
    pkt.clear();
    pkt.payload[0] = p.pub[0];
    pkt.payload[1] = selfHash();
    size_t enc = encryptThenMac(secret, plain, n, pkt.payload + 2);
    if (enc == 0) return false;
    pkt.payloadLen = 2 + enc;
    return true;
}

// Answers a request like upstream BaseChatMesh: a flooded request gets a
// PATH return with the RESPONSE embedded, a DIRECT one a RESPONSE.
bool sendEzResponse(PeerState& p, const ParsedPacket& in, uint32_t tag, const uint8_t* data,
                    size_t len) {
    uint8_t plain[datagram::kMaxPlain];
    size_t n = datagram::buildEzResp(tag, data, len, plain, sizeof(plain));
    if (n == 0) return false;
    bool flood = in.routeType == RouteType::FLOOD || in.routeType == RouteType::TRANSPORT_FLOOD;
    if (flood && sendPathReturn(p, in, PayloadType::RESPONSE, plain, n, false)) return true;
    MeshPacket pkt;
    if (!sealDatagram(p, plain, n, pkt)) return false;
    return sendToPeer(pkt, p, PayloadType::RESPONSE);
}

uint32_t g_lastReqTag = 0;

// Sends an ezOS request. zeroHop: DIRECT with an empty path, so no
// repeater relays it (signal-test direct link). flood: FLOOD even when a
// route is known (signal-test flood reply); the node's default scope applies.
bool sendEzRequest(PeerState& p, uint8_t type, const uint8_t* data, size_t len, bool zeroHop,
                   bool flood = false) {
    uint32_t tag = (uint32_t)time(nullptr);
    if (tag <= g_lastReqTag) tag = g_lastReqTag + 1;
    g_lastReqTag = tag;
    uint8_t plain[datagram::kMaxPlain];
    size_t n = datagram::buildEzReq(tag, type, data, len, plain, sizeof(plain));
    MeshPacket pkt;
    if (n == 0 || !sealDatagram(p, plain, n, pkt)) return false;
    if (zeroHop) {
        pkt.header = makeHeader(RouteType::DIRECT, PayloadType::REQ);
        return sendOut(pkt);
    }
    if (flood) {
        pkt.header = makeHeader(RouteType::FLOOD, PayloadType::REQ);
        return sendOut(pkt);
    }
    return sendToPeer(pkt, p, PayloadType::REQ);
}

struct AdminReplyCtx {
    PeerState* peer;
    const ParsedPacket* in;
    uint32_t tag;
    datagram::ReqExt ext;
};

// Sends one part of a multi-part reply. The first part answers like a
// single reply (PATH return for a flooded request, so the requester learns
// a route). Later parts of a flooded request go DIRECT along the reverse
// of the path the request took, instead of flooding once per part.
bool sendEzRespPart(PeerState& p, const ParsedPacket& in, uint32_t tag, const uint8_t* reply,
                    size_t len, size_t idx, bool first) {
    uint8_t plain[datagram::kMaxPlain];
    size_t n = datagram::buildEzRespPart(tag, reply, len, idx, plain, sizeof(plain));
    if (n == 0) return false;
    bool flood = isFloodRoute(in);
    if (first && flood && sendPathReturn(p, in, PayloadType::RESPONSE, plain, n, false)) return true;
    MeshPacket pkt;
    if (!sealDatagram(p, plain, n, pkt)) return false;
    if (flood) {
        uint8_t hs = in.pathHashSize ? in.pathHashSize : 1;
        size_t hops = in.pathLen / hs;
        pkt.header = makeHeader(RouteType::DIRECT, PayloadType::RESPONSE);
        pkt.pathHashSize = hs;
        pkt.pathLen = hops * hs;
        for (size_t h = 0; h < hops; h++) memcpy(pkt.path + h * hs, in.path + (hops - 1 - h) * hs, hs);
        return sendOut(pkt);
    }
    return sendToPeer(pkt, p, PayloadType::RESPONSE);
}

bool adminReply(const uint8_t* frame, size_t len, void* ctx) {
    auto* c = static_cast<AdminReplyCtx*>(ctx);
    if (!c->ext.multi) {
        if (len > datagram::kMaxRespData) return false;
        return sendEzResponse(*c->peer, *c->in, c->tag, frame, len);
    }
    size_t total = datagram::partCount(len);
    if (total == 0) return false;
    bool any = false, first = true;
    for (size_t i = 0; i < total; i++) {
        if (c->ext.mask && !(c->ext.mask & (1u << i))) continue;
        any |= sendEzRespPart(*c->peer, *c->in, c->tag, frame, len, i, first);
        first = false;
    }
    return any;
}

// Recent (peer hash, tag) pairs: drops the second copy of a flood heard
// over two paths, and replays within this boot. Admin frames carry
// their own persisted counter on top.
struct SeenReq {
    uint8_t src;
    uint32_t tag;
};
SeenReq g_seenReq[16] = {};
size_t g_seenReqNext = 0;

bool reqSeen(uint8_t src, uint32_t tag) {
    for (const auto& e : g_seenReq) {
        if (e.tag == tag && e.src == src && tag != 0) return true;
    }
    g_seenReq[g_seenReqNext] = {src, tag};
    g_seenReqNext = (g_seenReqNext + 1) % (sizeof(g_seenReq) / sizeof(g_seenReq[0]));
    return false;
}

// Returns true when the REQ was addressed to us and decrypted.
bool onEzReq(const ParsedPacket& in) {
    uint8_t plain[MAX_PACKET_PAYLOAD];
    uint8_t fromPub[32];
    const uint8_t* pub = nullptr;
    size_t len = decryptReq(in, plain, &pub);
    if (len == 0) return false;
    memcpy(fromPub, pub, 32);  // pub points into the peer table, which may recycle
    const uint8_t* from = fromPub;
    datagram::EzReq rq;
    if (!datagram::parseEzReq(plain, len, rq)) return true;  // upstream type: not served
    if (reqSeen(from[0], rq.tag)) return true;
    PeerState& p = peerFor(from);
    switch (rq.type) {
        case datagram::kReqCaps: {
            uint8_t caps[64];
            size_t n = datagram::buildCaps(
                datagram::kFeatCustom | datagram::kFeatAdmin | datagram::kFeatHomeNode,
                homecfg::firmwareVersion(), caps, sizeof(caps));
            if (n) {
                g_deferMs = kReplyDelayMs;
                sendEzResponse(p, in, rq.tag, caps, n);
                g_deferMs = 0;
            }
            break;
        }
        case datagram::kReqCustom: {
            // [flags:1][subtype:4][data]; only the signal-test subtype is served.
            if (rq.len < 5 || memcmp(rq.data + 1, "SIGT", 4) != 0) break;
            // Body cap: datagram data limit minus flags + subtype.
            char body[datagram::kMaxReqData - 5 + 1];
            int n = sigtReplyBody(from, in, (const char*)rq.data + 5, rq.len - 5, body, sizeof(body));
            if (n == 0) break;
            uint8_t frame[datagram::kMaxReqData];
            frame[0] = 0;  // flags: no ACK requested
            memcpy(frame + 1, "SIGT", 4);
            memcpy(frame + 5, body, n);
            // Reply like the ping arrived: zero-hop for a direct ping (the
            // direct link), FLOOD for a flood ping, waiting until the
            // repeaters have re-broadcast the ping.
            bool flood = isFloodRoute(in);
            g_deferMs = flood ? kFloodReplyDelayMs : kReplyDelayMs;
            sendEzRequest(p, datagram::kReqCustom, frame, 5 + (size_t)n, !flood, flood);
            g_deferMs = 0;
            break;
        }
        case datagram::kReqAdmin: {
            AdminReplyCtx ctx{&p, &in, rq.tag, datagram::parseReqExt(plain, len, rq)};
            homeadmin::onReqFrame(rq.data, rq.len, adminReply, &ctx, ctx.ext.multi);
            break;
        }
        default:
            break;
    }
    return true;
}

// DMs to the main identity already logged, so a retry is not logged twice.
lanapi::ReplayRing g_mainReplay;

bool onTextMsg(const ParsedPacket& in) {
    uint8_t plain[MAX_PACKET_PAYLOAD + 1];
    const NodeInfo* from = nullptr;
    size_t len = decryptFromPeer(in, plain, &from);
    if (len <= 5) return false;
    plain[len] = 0;
    uint8_t txtType = plain[4] >> 2;
    if (txtType != TXT_TYPE_PLAIN) return true;  // ours, but CLI/signed types aren't supported
    size_t textLen = strnlen((const char*)plain + 5, len - 5);

    bool flood = in.routeType == RouteType::FLOOD || in.routeType == RouteType::TRANSPORT_FLOOD;
    uint8_t f[kMaxFrame];
    size_t i = encodeContactMsg((int8_t)(in.snr * 4), from->publicKey,
                                flood ? encodePathLen(in.pathLen, in.pathHashSize) : 0xFF,
                                TXT_TYPE_PLAIN, plainTs(plain), plain + 5, textLen, f);
    queueOffline(f, i);

    // ACK = sha256(timestamp + flags + text + sender pubkey)[0..4]
    uint8_t hashIn[5 + kMaxText + 32];
    size_t h = 5 + (textLen > kMaxText ? kMaxText : textLen);
    memcpy(hashIn, plain, h);
    memcpy(hashIn + h, from->publicKey, 32);
    uint8_t digest[32];
    ezcrypto::sha256(hashIn, h + 32, digest);
    uint32_t ack;
    memcpy(&ack, digest, 4);
    if (!g_mainReplay.seen(in.payload[1], ack)) {
        lanlog::logDm(g_mesh->getIdentity().getNodeName(), *from, plain + 5, textLen, plainTs(plain), in);
    }
    // A signal-test ping's ACK and reply both wait (see sendOut); the
    // reply is queued after the ACK, so it never overtakes it.
    bool isPing = textLen > sizeof(kSigtPing) - 1 &&
                  memcmp(plain + 5, kSigtPing, sizeof(kSigtPing) - 1) == 0;
    if (isPing) g_deferMs = flood ? kFloodReplyDelayMs : kReplyDelayMs;
    sendAck(peerFor(from->publicKey), in, ack);
    if (isPing) {
        g_deferMs += 400;  // jitter is < 300 ms, so the reply stays behind the ACK
        sigtReplyDm(from, in, (const char*)plain + 5, textLen);
    }
    g_deferMs = 0;
    return true;
}

bool onPath(const ParsedPacket& in) {
    uint8_t plain[MAX_PACKET_PAYLOAD + 1];
    const NodeInfo* from = nullptr;
    size_t len = decryptFromPeer(in, plain, &from);
    if (len < 1) return false;
    uint8_t plb = plain[0];
    uint8_t hs = (plb >> 6) + 1;
    uint8_t hops = plb & 0x3F;
    size_t pathBytes = (size_t)hops * hs;
    if (hs > MAX_PATH_HASH_SIZE || 1 + pathBytes > len || pathBytes > kUpstreamPathSize) return true;

    PeerState& p = peerFor(from->publicKey);
    p.outPathLenByte = plb;
    memset(p.outPath, 0, sizeof(p.outPath));
    memcpy(p.outPath, plain + 1, pathBytes);
    uint8_t push[33];
    push[0] = PUSH_PATH_UPDATED;
    memcpy(push + 1, from->publicKey, 32);
    writeFrame(push, sizeof(push));

    size_t off = 1 + pathBytes;
    if (off + 5 <= len && plain[off] == PayloadType::ACK) {
        uint32_t ack;
        memcpy(&ack, plain + off + 1, 4);
        handleAck(ack);
    }
    // Upstream answers a flooded PATH with a reciprocal one sent DIRECT,
    // so the other side learns its route to us too.
    if (in.routeType == RouteType::FLOOD || in.routeType == RouteType::TRANSPORT_FLOOD) {
        sendPathReturn(p, in, 0, nullptr, 0, true);
    }
    return true;
}

uint32_t g_nameHidden = 0;

void onGroupText(const ParsedPacket& in) {
    if (in.payloadLen < 1 + 2 + 16) return;
    for (uint8_t idx = 0; idx < kMaxChannels; idx++) {
        Channel& c = g_channels[idx];
        if (!c.used || c.hash != in.payload[0]) continue;
        uint8_t key[32] = {};
        memcpy(key, c.secret, 16);
        uint8_t plain[MAX_PACKET_PAYLOAD + 1];
        size_t len = macThenDecrypt(key, in.payload + 1, in.payloadLen - 1, plain);
        if (len <= 5) continue;
        plain[len] = 0;
        size_t textLen = strnlen((const char*)plain + 5, len - 5);
        // Channel spam rules (sender name / text): not shown to the
        // companion app, not logged to the hub. The relay drop happens in
        // the spam filter itself.
        const char *sender, *body;
        size_t senderLen, bodyLen;
        if (spam::channelParts(plain, len, sender, senderLen, body, bodyLen) &&
            spam::instance().chanRuleHit(sender, senderLen, body, bodyLen)) {
            g_nameHidden++;
            return;
        }
        bool flood = in.routeType == RouteType::FLOOD || in.routeType == RouteType::TRANSPORT_FLOOD;
        uint8_t f[kMaxFrame];
        size_t i = encodeChannelMsg((int8_t)(in.snr * 4), idx,
                                    flood ? encodePathLen(in.pathLen, in.pathHashSize) : 0xFF,
                                    TXT_TYPE_PLAIN, plainTs(plain), plain + 5, textLen, f);
        queueOffline(f, i);
        lanlog::logChannel(c.name, isPublicChannel(c), plain + 5, textLen, plainTs(plain), in);
        return;
    }
}

// MeshCore packet hook. Returns {handled, rebroadcast}; handled=true stops
// MeshCore from relaying a packet that was addressed to us.
std::pair<bool, bool> onPacket(const ParsedPacket& in) {
    switch (in.payloadType) {
        case PayloadType::TXT_MSG:
            return {onTextMsg(in) || idents::onTextMsg(in), false};
        case PayloadType::PATH:
            return {onPath(in) || idents::onPath(in), false};
        case PayloadType::ACK:
            if (in.payloadLen >= 4) {
                uint32_t ack;
                memcpy(&ack, in.payload, 4);
                for (auto& e : g_acks) {
                    if (e.used && e.ack == ack) {
                        handleAck(ack);
                        return {true, false};
                    }
                }
            }
            return {false, false};
        case PayloadType::MULTIPART:
            // [remaining:4 | type:4][inner]; only multipart ACKs are
            // sent upstream (Mesh.cpp onRecvPacket, sendAckTo).
            if (in.payloadLen >= 5 && (in.payload[0] & 0x0F) == PayloadType::ACK) {
                uint32_t ack;
                memcpy(&ack, in.payload + 1, 4);
                for (auto& e : g_acks) {
                    if (e.used && e.ack == ack) {
                        handleAck(ack);
                        return {true, false};
                    }
                }
            }
            return {false, false};
        case PayloadType::REQ:
            return {onEzReq(in), false};
        case PayloadType::GRP_TXT:
            onGroupText(in);
            return {false, false};
        case PayloadType::ADVERT:
            if (in.payloadLen >= 32) {
                uint8_t push[33];
                push[0] = PUSH_ADVERT;
                memcpy(push + 1, in.payload, 32);
                writeFrame(push, sizeof(push));
            }
            return {false, false};
        case PayloadType::RAW_CUSTOM:
            // Mailbox sync frames between home nodes (mesh_link.h).
            return {meshlink::onRawCustom(in), false};
        default:
            return {false, false};
    }
}

// ---------------------------------------------------------------------------
// Command handling

void cmdDeviceQuery() {
    DeviceInfo d = {};
    d.maxContactsHalf = kMaxContactsReported / 2;
    d.maxChannels = kMaxChannels;
    d.buildDate = __DATE__;
    d.model = "Heltec V3 (ezOS home node)";
    d.version = "ezos-home";
    d.repeat = g_mesh->isRepeaterMode() ? 1 : 0;
    uint8_t f[kMaxFrame];
    writeFrame(f, encodeDeviceInfo(d, f));
}

void cmdAppStart() {
    const RadioConfig& rc = g_mesh->getRadio()->getConfig();
    SelfInfo s = {};
    // adv_type: what this node advertises (repeater while repeating).
    s.advType = g_mesh->isRepeaterMode() ? 2 : 1;
    s.txPower = (uint8_t)rc.txPower;
    s.maxTxPower = 22;  // SX1262 max
    memcpy(s.pub, selfPub(), 32);
    s.freqKhz = (uint32_t)(rc.frequency * 1000.0f + 0.5f);
    s.bwHz = (uint32_t)(rc.bandwidth * 1000.0f + 0.5f);
    s.sf = rc.spreadingFactor;
    s.cr = rc.codingRate;
    s.name = g_mesh->getIdentity().getNodeName();
    uint8_t f[kMaxFrame];
    writeFrame(f, encodeSelfInfo(s, f));
}

void cmdGetContacts(const uint8_t* cmd, size_t len) {
    uint32_t since = 0;
    if (len >= 5) memcpy(&since, cmd + 1, 4);
    uint32_t count = 0;
    for (const auto& n : g_mesh->getNodes()) {
        if (n.hasPublicKey) count++;
    }
    uint8_t start[5];
    writeFrame(start, encodeCodeU32(RESP_CONTACTS_START, count, start));
    uint32_t newest = 0;
    for (const auto& n : g_mesh->getNodes()) {
        if (!n.hasPublicKey || n.advertTimestamp <= since) continue;
        writeContact(RESP_CONTACT, n);
        if (n.advertTimestamp > newest) newest = n.advertTimestamp;
    }
    uint8_t end[5];
    writeFrame(end, encodeCodeU32(RESP_END_OF_CONTACTS, newest, end));
}

// Encrypt and send a plain TXT_MSG to `to`. Returns false when the secret or
// the send fails; *ackOut gets the ACK hash the recipient will answer with.
bool sendPlainText(const NodeInfo* to, uint32_t ts, uint8_t attempt, const uint8_t* text,
                   size_t textLen, uint32_t* ackOut, bool* floodOut, bool forceFlood) {
    PeerState& p = peerFor(to->publicKey);
    const uint8_t* secret = secretFor(p);
    if (!secret) return false;

    uint8_t plain[5 + kMaxText + 32];
    memcpy(plain, &ts, 4);
    plain[4] = attempt & 3;
    memcpy(plain + 5, text, textLen);
    memcpy(plain + 5 + textLen, selfPub(), 32);
    uint8_t digest[32];
    ezcrypto::sha256(plain, 5 + textLen + 32, digest);
    if (ackOut) memcpy(ackOut, digest, 4);

    MeshPacket pkt;
    pkt.clear();
    pkt.payload[0] = to->publicKey[0];
    pkt.payload[1] = selfHash();
    size_t enc = encryptThenMac(secret, plain, 5 + textLen, pkt.payload + 2);
    if (enc == 0) return false;
    pkt.payloadLen = 2 + enc;
    if (floodOut) *floodOut = forceFlood || p.outPathLenByte == kOutPathUnknown;
    if (forceFlood) {
        pkt.header = makeHeader(RouteType::FLOOD, PayloadType::TXT_MSG);
        return sendOut(pkt);
    }
    return sendToPeer(pkt, p, PayloadType::TXT_MSG);
}

void cmdSendTxt(uint8_t* cmd, size_t len) {
    uint8_t txtType = cmd[1];
    uint8_t attempt = cmd[2];
    uint32_t ts;
    memcpy(&ts, cmd + 3, 4);
    const NodeInfo* to = findContactByPrefix(cmd + 7, 6);
    if (!to) { writeErr(ERR_NOT_FOUND); return; }
    if (txtType != TXT_TYPE_PLAIN) { writeErr(ERR_UNSUPPORTED_CMD); return; }
    size_t textLen = len - 13;
    if (textLen > kMaxText) { writeErr(ERR_ILLEGAL_ARG); return; }

    PeerState& p = peerFor(to->publicKey);
    uint32_t expectedAck = 0;
    bool flood = false;
    if (!sendPlainText(to, ts, attempt, cmd + 13, textLen, &expectedAck, &flood)) {
        writeErr(ERR_TABLE_FULL);
        return;
    }

    ExpectedAck& e = g_acks[g_nextAck];
    g_nextAck = (g_nextAck + 1) % (sizeof(g_acks) / sizeof(g_acks[0]));
    e.used = true;
    e.ack = expectedAck;
    e.sentAt = millis();

    // Suggested timeout, roughly upstream's: flood waits longer than direct.
    uint32_t timeout = flood ? 12000 : 4000 + 2000 * (p.outPathLenByte & 0x3F);
    uint8_t f[10];
    writeFrame(f, encodeSent(flood, expectedAck, timeout, f));
}

void cmdSendChannelTxt(uint8_t* cmd, size_t len) {
    uint8_t txtType = cmd[1];
    uint8_t idx = cmd[2];
    if (txtType != TXT_TYPE_PLAIN) { writeErr(ERR_UNSUPPORTED_CMD); return; }
    if (idx >= kMaxChannels || !g_channels[idx].used) { writeErr(ERR_NOT_FOUND); return; }
    const Channel& c = g_channels[idx];
    uint8_t plain[5 + kMaxText + 1];
    memcpy(plain, cmd + 3, 4);
    plain[4] = 0;
    int prefix = snprintf((char*)plain + 5, kMaxText, "%s: ", g_mesh->getIdentity().getNodeName());
    if (prefix < 0) prefix = 0;
    size_t textLen = len - 7;
    if (prefix + textLen > kMaxText) textLen = kMaxText - prefix;
    memcpy(plain + 5 + prefix, cmd + 7, textLen);

    uint8_t key[32] = {};
    memcpy(key, c.secret, 16);
    MeshPacket pkt;
    pkt.clear();
    pkt.header = makeHeader(RouteType::FLOOD, PayloadType::GRP_TXT);
    pkt.payload[0] = c.hash;
    size_t enc = encryptThenMac(key, plain, 5 + prefix + textLen, pkt.payload + 1);
    if (enc == 0 || 1 + enc > MAX_PACKET_PAYLOAD) { writeErr(ERR_ILLEGAL_ARG); return; }
    pkt.payloadLen = 1 + enc;
    if (g_mesh->sendLocal(pkt)) writeOk(); else writeErr(ERR_TABLE_FULL);
}

void handleCommand(uint8_t* cmd, size_t len) {
    if (len == 0) return;
    switch (cmd[0]) {
        case CMD_DEVICE_QUERY:
            if (len >= 2) { cmdDeviceQuery(); return; }
            break;
        case CMD_APP_START:
            if (len >= 8) { cmdAppStart(); return; }
            break;
        case CMD_GET_CONTACTS:
            cmdGetContacts(cmd, len);
            return;
        case CMD_GET_CONTACT_BY_KEY:
            if (len >= 33) {
                const NodeInfo* n = findContactByPrefix(cmd + 1, 32);
                if (n) writeContact(RESP_CONTACT, *n); else writeErr(ERR_NOT_FOUND);
                return;
            }
            break;
        case CMD_RESET_PATH:
            if (len >= 33) {
                const NodeInfo* n = findContactByPrefix(cmd + 1, 32);
                if (!n) { writeErr(ERR_NOT_FOUND); return; }
                peerFor(n->publicKey).outPathLenByte = kOutPathUnknown;
                writeOk();
                return;
            }
            break;
        case CMD_SEND_TXT_MSG:
            if (len >= 14) { cmdSendTxt(cmd, len); return; }
            break;
        case CMD_SEND_CHANNEL_TXT_MSG:
            if (len >= 7) { cmdSendChannelTxt(cmd, len); return; }
            break;
        case CMD_SYNC_NEXT_MESSAGE:
            if (!g_offline.empty()) {
                QueuedFrame q = g_offline.front();
                g_offline.pop_front();
                writeFrame(q.data, q.len);
            } else {
                uint8_t b = RESP_NO_MORE_MESSAGES;
                writeFrame(&b, 1);
            }
            return;
        case CMD_GET_DEVICE_TIME: {
            uint8_t f[5];
            writeFrame(f, encodeCodeU32(RESP_CURR_TIME, (uint32_t)time(nullptr), f));
            return;
        }
        case CMD_SET_DEVICE_TIME:
            if (len >= 5) {
                uint32_t secs;
                memcpy(&secs, cmd + 1, 4);
                // Once the clock is valid (NTP), a client may only nudge it:
                // mailbox expiry and replay checks depend on it.
                time_t cur = time(nullptr);
                if (cur > kClockValidAfter) {
                    long delta = (long)secs - (long)cur;
                    if (delta > kMaxClockNudgeS || delta < -kMaxClockNudgeS) {
                        writeErr(ERR_ILLEGAL_ARG);
                        return;
                    }
                }
                struct timeval tv = {(time_t)secs, 0};
                settimeofday(&tv, nullptr);
                writeOk();
                return;
            }
            break;
        case CMD_SEND_SELF_ADVERT: {
            bool flood = len >= 2 && cmd[1] == 1;
            if (g_mesh->sendAnnounce(flood)) writeOk(); else writeErr(ERR_TABLE_FULL);
            return;
        }
        case CMD_SET_ADVERT_NAME:
            if (len >= 2) {
                char name[MAX_NODE_NAME + 1];
                size_t n = len - 1;
                if (n > MAX_NODE_NAME) n = MAX_NODE_NAME;
                memcpy(name, cmd + 1, n);
                name[n] = '\0';
                Identity& id = const_cast<Identity&>(g_mesh->getIdentity());
                if (id.setNodeName(name)) writeOk(); else writeErr(ERR_ILLEGAL_ARG);
                return;
            }
            break;
        case CMD_GET_BATT_AND_STORAGE: {
            uint8_t f[11];
            writeFrame(f, encodeBattAndStorage((uint16_t)battery::millivolts(), 0, 0, f));
            return;
        }
        case CMD_GET_CHANNEL:
            if (len >= 2) {
                uint8_t idx = cmd[1];
                if (idx >= kMaxChannels) { writeErr(ERR_NOT_FOUND); return; }
                uint8_t f[kMaxFrame];
                writeFrame(f, encodeChannelInfo(idx, g_channels[idx].name, g_channels[idx].secret, f));
                return;
            }
            break;
        case CMD_SET_CHANNEL:
            if (len >= 2 + 32 + 32) { writeErr(ERR_UNSUPPORTED_CMD); return; }
            if (len >= 2 + 32 + 16) {
                uint8_t idx = cmd[1];
                if (idx >= kMaxChannels) { writeErr(ERR_NOT_FOUND); return; }
                Channel& c = g_channels[idx];
                memcpy(c.name, cmd + 2, 32);
                c.name[31] = '\0';
                memcpy(c.secret, cmd + 34, 16);
                c.used = c.name[0] != '\0';
                setChannelHash(c);
                if (saveChannel(idx)) writeOk(); else writeErr(ERR_TABLE_FULL);
                return;
            }
            break;
        default:
            writeErr(ERR_UNSUPPORTED_CMD);
            return;
    }
    writeErr(ERR_ILLEGAL_ARG);
}

void feedByte(uint8_t b) {
    switch (g_rxState) {
        case RxState::WaitStart:
            if (b == '<') g_rxState = RxState::Len0;
            break;
        case RxState::Len0:
            g_rxExpect = b;
            g_rxState = RxState::Len1;
            break;
        case RxState::Len1:
            g_rxExpect |= (uint16_t)b << 8;
            g_rxLen = 0;
            // Oversized frames are read to the end and dropped so the
            // parser stays in sync with the stream.
            g_rxDiscard = g_rxExpect > kMaxFrame;
            g_rxState = g_rxExpect == 0 ? RxState::WaitStart : RxState::Body;
            break;
        case RxState::Body:
            if (!g_rxDiscard) g_rxBuf[g_rxLen] = b;
            g_rxLen++;
            if (g_rxLen >= g_rxExpect) {
                g_rxState = RxState::WaitStart;
                if (g_rxDiscard) {
                    writeErr(ERR_ILLEGAL_ARG);
                } else {
                    g_rxBuf[g_rxLen] = 0;
                    handleCommand(g_rxBuf, g_rxLen);
                }
            }
            break;
    }
}

}  // namespace

uint32_t nameHiddenCount() { return g_nameHidden; }

void begin(MeshCore* mesh) {
    g_mesh = mesh;
    loadChannels();
    g_mesh->setPacketCallback(onPacket);
}

namespace {
bool g_enabled = false;
bool g_enabledLoaded = false;

bool isPrivateLan(const IPAddress& ip) {
    uint8_t a = ip[0], b = ip[1];
    return a == 10 || (a == 172 && (b & 0xF0) == 16) || (a == 192 && b == 168) ||
           (a == 169 && b == 254);
}
}  // namespace

bool enabled() {
    if (!g_enabledLoaded) {
        Preferences prefs;
        if (prefs.begin("ezhome", true)) {
            g_enabled = prefs.getString("companion", "0") == "1";
            prefs.end();
        }
        g_enabledLoaded = true;
    }
    return g_enabled;
}

bool setEnabled(bool on) {
    Preferences prefs;
    if (!prefs.begin("ezhome", false)) return false;
    bool ok = prefs.putString("companion", on ? "1" : "0") > 0;
    prefs.end();
    if (!ok) return false;
    g_enabled = on;
    g_enabledLoaded = true;
    if (on) {
        if (WiFi.status() == WL_CONNECTED) startServer();
    } else {
        if (g_client) g_client.stop();
        if (g_serverStarted) {
            g_server.end();
            g_serverStarted = false;
        }
    }
    return true;
}

void startServer() {
    if (g_serverStarted || !enabled()) return;
    g_server.begin();
    g_server.setNoDelay(true);
    g_serverStarted = true;
}

void loop() {
    if (g_mesh) flushDelayed();
    if (!g_serverStarted) return;
    WiFiClient incoming = g_server.accept();
    if (incoming && !isPrivateLan(incoming.remoteIP())) {
        incoming.stop();
    } else if (incoming) {
        // One app at a time, as on upstream companions: a new connection
        // replaces the old one.
        if (g_client) g_client.stop();
        g_client = incoming;
        g_client.setNoDelay(true);
        g_rxState = RxState::WaitStart;
    }
    if (g_client && !g_client.connected()) {
        g_client.stop();
    }
    int budget = 512;
    while (g_client && g_client.available() > 0 && budget-- > 0) {
        int b = g_client.read();
        if (b < 0) break;
        feedByte((uint8_t)b);
    }
}

bool clientConnected() { return g_client && g_client.connected(); }
size_t queuedMessages() { return g_offline.size(); }

// ---------------------------------------------------------------------------
// Channels for the LAN log and send API (issue #576)

bool findChannel(const char* name, uint8_t& idx, bool& isPublic) {
    for (uint8_t i = 0; i < kMaxChannels; i++) {
        if (g_channels[i].used && strcmp(g_channels[i].name, name) == 0) {
            idx = i;
            isPublic = isPublicChannel(g_channels[i]);
            return true;
        }
    }
    return false;
}

const char* channelNameForHash(uint8_t hash) {
    for (uint8_t i = 0; i < kMaxChannels; i++) {
        if (g_channels[i].used && g_channels[i].hash == hash) return g_channels[i].name;
    }
    return nullptr;
}

bool sendChannelText(uint8_t idx, const char* sender, const char* text, size_t len, uint32_t* idOut) {
    if (idx >= kMaxChannels || !g_channels[idx].used || !g_mesh) return false;
    const Channel& c = g_channels[idx];
    uint8_t plain[5 + kMaxText + 1];
    uint32_t ts = g_mesh->nextWireTime();
    if (ts == 0) return false;
    memcpy(plain, &ts, 4);
    plain[4] = 0;
    int prefix = snprintf((char*)plain + 5, kMaxText, "%s: ", sender);
    if (prefix < 0 || (size_t)prefix >= kMaxText) return false;
    size_t textLen = lanapi::utf8Prefix(text, len, kMaxText - prefix);
    memcpy(plain + 5 + prefix, text, textLen);
    uint8_t key[32] = {};
    memcpy(key, c.secret, 16);
    MeshPacket pkt;
    pkt.clear();
    pkt.header = makeHeader(RouteType::FLOOD, PayloadType::GRP_TXT);
    pkt.payload[0] = c.hash;
    size_t enc = encryptThenMac(key, plain, 5 + prefix + textLen, pkt.payload + 1);
    if (enc == 0 || 1 + enc > MAX_PACKET_PAYLOAD) return false;
    pkt.payloadLen = 1 + enc;
    if (idOut) *idOut = lanlog::packetId(pkt.payload, pkt.payloadLen);
    return g_mesh->sendLocal(pkt);
}

String channelList() {
    String s;
    for (uint8_t i = 0; i < kMaxChannels; i++) {
        if (!g_channels[i].used) continue;
        if (s.length()) s += ", ";
        s += String(i) + ":" + g_channels[i].name;
    }
    return s.length() ? s : String("none");
}

// chan [list] | chan add <name> [<32 hex key>] | chan del <name>
// Without a key the name must start with '#' and the key is the MeshCore
// hashtag-channel key, SHA-256(name)[0..16]. Keys are never printed.
bool handleChanCommand(const String& cmd, const char* args, bool owner, String& reply, bool& ok) {
    if (cmd != "chan") return false;
    ok = true;
    char buf[128];
    strncpy(buf, args ? args : "", sizeof(buf) - 1);
    buf[sizeof(buf) - 1] = 0;
    char* save = nullptr;
    char* sub = strtok_r(buf, " ", &save);
    if (!sub || strcmp(sub, "list") == 0) { reply = channelList(); return true; }
    if (!owner) { reply = "owner only"; ok = false; return true; }
    char* name = strtok_r(nullptr, " ", &save);
    char* hex = strtok_r(nullptr, " ", &save);
    if (!name || strlen(name) == 0 || strlen(name) > 31) {
        reply = "usage: chan add <name> [hex32] | chan del <name>";
        ok = false;
        return true;
    }
    uint8_t idx;
    bool pub;
    if (strcmp(sub, "del") == 0) {
        if (!findChannel(name, idx, pub)) { reply = "no such channel"; ok = false; return true; }
        if (idx == 0) { reply = "slot 0 (Public) stays"; ok = false; return true; }
        Channel& c = g_channels[idx];
        memset(&c, 0, sizeof(c));
        ok = saveChannel(idx);
        reply = ok ? String("deleted ") + name : String("nvs write failed");
        return true;
    }
    if (strcmp(sub, "add") != 0) { reply = "usage: chan add|del|list"; ok = false; return true; }
    for (const char* q = name; *q; q++) {
        if (*q < 0x21 || *q > 0x7E) { reply = "name must be printable ASCII"; ok = false; return true; }
    }
    if (findChannel(name, idx, pub)) { reply = "channel exists"; ok = false; return true; }
    uint8_t secret[16];
    if (hex) {
        if (lanapi::parseHex(hex, secret, sizeof(secret)) != 16) {
            reply = "key must be 32 hex digits";
            ok = false;
            return true;
        }
    } else {
        if (name[0] != '#') { reply = "give a key, or a #name for a hashtag channel"; ok = false; return true; }
        uint8_t d[32];
        ezcrypto::sha256((const uint8_t*)name, strlen(name), d);
        memcpy(secret, d, 16);
    }
    for (uint8_t i = 1; i < kMaxChannels; i++) {
        if (g_channels[i].used) continue;
        Channel& c = g_channels[i];
        memset(&c, 0, sizeof(c));
        strncpy(c.name, name, sizeof(c.name) - 1);
        memcpy(c.secret, secret, 16);
        c.used = true;
        setChannelHash(c);
        ok = saveChannel(i);
        if (!ok) { memset(&c, 0, sizeof(c)); reply = "nvs write failed"; return true; }
        reply = String("added ") + name + " as ch" + i;
        return true;
    }
    reply = "no free channel slot";
    ok = false;
    return true;
}

}  // namespace companion
