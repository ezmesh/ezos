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
//   20 GET_BATT_AND_STORAGE (zeros; the Heltec battery ADC is not wired up)
//   22 DEVICE_QUERY
//   30 GET_CONTACT_BY_KEY
//   31 GET_CHANNEL / 32 SET_CHANNEL (128-bit secrets only)
// Pushes: ADVERT (0x80), PATH_UPDATED (0x81), SEND_CONFIRMED (0x82),
// MSG_WAITING (0x83).

#include "companion.h"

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

#include "../mesh/datagram.h"
#include "../mesh/meshcore.h"
#include "../util/ez_crypto.h"
#include "admin.h"
#include "home_config.h"
#include "mailbox.h"

namespace companion {
namespace {

// Command codes (client -> node).
constexpr uint8_t CMD_APP_START = 1;
constexpr uint8_t CMD_SEND_TXT_MSG = 2;
constexpr uint8_t CMD_SEND_CHANNEL_TXT_MSG = 3;
constexpr uint8_t CMD_GET_CONTACTS = 4;
constexpr uint8_t CMD_GET_DEVICE_TIME = 5;
constexpr uint8_t CMD_SET_DEVICE_TIME = 6;
constexpr uint8_t CMD_SEND_SELF_ADVERT = 7;
constexpr uint8_t CMD_SET_ADVERT_NAME = 8;
constexpr uint8_t CMD_SYNC_NEXT_MESSAGE = 10;
constexpr uint8_t CMD_RESET_PATH = 13;
constexpr uint8_t CMD_GET_BATT_AND_STORAGE = 20;
constexpr uint8_t CMD_DEVICE_QUERY = 22;
constexpr uint8_t CMD_GET_CONTACT_BY_KEY = 30;
constexpr uint8_t CMD_GET_CHANNEL = 31;
constexpr uint8_t CMD_SET_CHANNEL = 32;

// Response / push codes (node -> client).
constexpr uint8_t RESP_OK = 0;
constexpr uint8_t RESP_ERR = 1;
constexpr uint8_t RESP_CONTACTS_START = 2;
constexpr uint8_t RESP_CONTACT = 3;
constexpr uint8_t RESP_END_OF_CONTACTS = 4;
constexpr uint8_t RESP_SELF_INFO = 5;
constexpr uint8_t RESP_SENT = 6;
constexpr uint8_t RESP_CURR_TIME = 9;
constexpr uint8_t RESP_NO_MORE_MESSAGES = 10;
constexpr uint8_t RESP_BATT_AND_STORAGE = 12;
constexpr uint8_t RESP_DEVICE_INFO = 13;
constexpr uint8_t RESP_CONTACT_MSG_RECV_V3 = 16;
constexpr uint8_t RESP_CHANNEL_MSG_RECV_V3 = 17;
constexpr uint8_t RESP_CHANNEL_INFO = 18;
constexpr uint8_t PUSH_ADVERT = 0x80;
constexpr uint8_t PUSH_PATH_UPDATED = 0x81;
constexpr uint8_t PUSH_SEND_CONFIRMED = 0x82;
constexpr uint8_t PUSH_MSG_WAITING = 0x83;

constexpr uint8_t ERR_UNSUPPORTED_CMD = 1;
constexpr uint8_t ERR_NOT_FOUND = 2;
constexpr uint8_t ERR_TABLE_FULL = 3;
constexpr uint8_t ERR_ILLEGAL_ARG = 6;

// Protocol level reported in DEVICE_INFO. 10 = has the repeat flag (v9)
// and path_hash_mode (v10) bytes, which we fill in.
constexpr uint8_t kFirmwareVerCode = 10;
constexpr uint8_t kMaxChannels = 8;
constexpr uint8_t kMaxContactsReported = 64;
constexpr size_t kMaxFrame = 172;      // upstream MAX_FRAME_SIZE
constexpr size_t kMaxText = 160;       // upstream MAX_TEXT_LEN
constexpr size_t kOfflineQueueMax = 32;
constexpr size_t kUpstreamPathSize = 64;
constexpr uint8_t kOutPathUnknown = 0xFF;
constexpr uint8_t TXT_TYPE_PLAIN = 0;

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
    uint8_t secret[32];
    bool hasSecret = false;
    uint8_t outPathLenByte = kOutPathUnknown;  // upstream path_len encoding
    uint8_t outPath[kUpstreamPathSize] = {};
    uint32_t lastSigtMs = 0;  // last signal-test reply, for rate limiting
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
    g_client.write(buf, 3 + len);
}

void writeOk() {
    uint8_t b = RESP_OK;
    writeFrame(&b, 1);
}

void writeErr(uint8_t code) {
    uint8_t b[2] = {RESP_ERR, code};
    writeFrame(b, 2);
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

// ---------------------------------------------------------------------------
// Crypto helpers (upstream Utils::encryptThenMAC / MACThenDecrypt): AES-128
// ECB with the first 16 secret bytes, zero padded, prefixed by a 2-byte
// HMAC-SHA256 tag keyed with the full 32-byte secret.

size_t encryptThenMac(const uint8_t secret[32], const uint8_t* plain, size_t len, uint8_t* out) {
    size_t encLen = (len + 15) & ~(size_t)15;
    uint8_t padded[MAX_PACKET_PAYLOAD];
    if (encLen > sizeof(padded)) return 0;
    memset(padded, 0, encLen);
    memcpy(padded, plain, len);
    if (!ezcrypto::aes128EcbEncrypt(secret, padded, out + 2, encLen)) return 0;
    uint8_t mac[32];
    if (!ezcrypto::hmacSha256(secret, 32, out + 2, encLen, mac)) return 0;
    out[0] = mac[0];
    out[1] = mac[1];
    return 2 + encLen;
}

size_t macThenDecrypt(const uint8_t secret[32], const uint8_t* in, size_t len, uint8_t* out) {
    if (len <= 2) return 0;
    size_t encLen = len - 2;
    if (encLen % 16 != 0) return 0;
    uint8_t mac[32];
    if (!ezcrypto::hmacSha256(secret, 32, in + 2, encLen, mac)) return 0;
    if (mac[0] != in[0] || mac[1] != in[1]) return 0;
    if (!ezcrypto::aes128EcbDecrypt(secret, in + 2, out, encLen)) return 0;
    return encLen;
}

const uint8_t* selfPub() { return g_mesh->getIdentity().getPublicKey(); }
uint8_t selfHash() { return selfPub()[0]; }

PeerState& peerFor(const uint8_t* pub) {
    for (auto& p : g_peers) {
        if (memcmp(p.pub, pub, 32) == 0) return p;
    }
    PeerState p;
    memcpy(p.pub, pub, 32);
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
uint8_t contactType(const NodeInfo& n) {
    switch (n.role) {
        case ROLE_REPEATER: return 2;
        case ROLE_ROUTER: return 3;
        case ROLE_SENSOR: return 4;
        default: return 1;
    }
}

void writeContact(uint8_t code, const NodeInfo& n) {
    uint8_t f[kMaxFrame];
    size_t i = 0;
    PeerState& p = peerFor(n.publicKey);
    f[i++] = code;
    memcpy(f + i, n.publicKey, 32); i += 32;
    f[i++] = contactType(n);
    f[i++] = 0;  // flags
    f[i++] = p.outPathLenByte;
    memcpy(f + i, p.outPath, kUpstreamPathSize); i += kUpstreamPathSize;
    memset(f + i, 0, 32);
    strncpy((char*)f + i, n.name, 31); i += 32;
    uint32_t lastAdvert = n.advertTimestamp;
    memcpy(f + i, &lastAdvert, 4); i += 4;
    int32_t lat = n.hasLocation ? (int32_t)(n.latitude * 1e6f) : 0;
    int32_t lon = n.hasLocation ? (int32_t)(n.longitude * 1e6f) : 0;
    memcpy(f + i, &lat, 4); i += 4;
    memcpy(f + i, &lon, 4); i += 4;
    memcpy(f + i, &lastAdvert, 4); i += 4;  // lastmod
    writeFrame(f, i);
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
}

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
    return ok;
}

// ---------------------------------------------------------------------------
// Outgoing mesh traffic

uint8_t encodePathLen(uint8_t pathBytes, uint8_t hashSize) {
    uint8_t hs = hashSize ? hashSize : 1;
    return (uint8_t)(((hs - 1) << 6) | ((pathBytes / hs) & 0x3F));
}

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
    if (n + 2 + 15 + 2 > MAX_PACKET_PAYLOAD) return false;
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
            f[0] = PUSH_SEND_CONFIRMED;
            memcpy(f + 1, &ack, 4);
            uint32_t rtt = millis() - e.sentAt;
            memcpy(f + 5, &rtt, 4);
            writeFrame(f, sizeof(f));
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

// ---------------------------------------------------------------------------
// Signal-test responder (lua/services/signal_test.lua on the T-Deck), so a
// T-Deck can map coverage against this always-on node. Answers the owner,
// admins and the owner's synced contacts, at most once per kSigtMinGapMs per
// peer. Each reply carries how this node heard the ping (RSSI, SNR x10, hops).
//   DM:     https://ezme.sh/#sigt/v1?k=P&n=<nonce>
//        -> https://ezme.sh/#sigt/v1?k=R&n=<nonce>&r=<rssi>&s=<snr10>&h=<hops>
//   Direct: RAW_CUSTOM, custom_packets frame [len:2 LE][flags:1]["SIGT"][data]
//           data "P<nonce>" -> "R<nonce>;<rssi>;<snr10>;<hops>"

bool sendPlainText(const NodeInfo* to, uint32_t ts, uint8_t attempt, const uint8_t* text,
                   size_t textLen, uint32_t* ackOut, bool* floodOut, bool forceFlood = false);

constexpr uint32_t kSigtMinGapMs = 3000;
constexpr char kSigtPing[] = "https://ezme.sh/#sigt/v1?k=P&n=";

bool sigtAllowed(const NodeInfo* from) {
    if (!homeadmin::isAdmin(from->publicKey) && !mailbox::isContactHash(from->publicKey[0])) {
        return false;
    }
    PeerState& p = peerFor(from->publicKey);
    uint32_t now = millis();
    if (p.lastSigtMs != 0 && now - p.lastSigtMs < kSigtMinGapMs) return false;
    p.lastSigtMs = now;
    return true;
}

// Copies the alphanumeric nonce at s (max 16 chars). Returns its length.
size_t sigtNonce(const char* s, size_t len, char out[17]) {
    size_t n = 0;
    while (n < len && n < 16 && isalnum((unsigned char)s[n])) { out[n] = s[n]; n++; }
    out[n] = 0;
    return n;
}

uint8_t hopsOf(const ParsedPacket& in) {
    uint8_t hs = in.pathHashSize ? in.pathHashSize : 1;
    return in.pathLen / hs;
}

uint32_t g_lastSigtTs = 0;

void sigtReplyDm(const NodeInfo* from, const ParsedPacket& in, const char* text, size_t len) {
    size_t pre = sizeof(kSigtPing) - 1;
    if (len <= pre || memcmp(text, kSigtPing, pre) != 0) return;
    char nonce[17];
    if (sigtNonce(text + pre, len - pre, nonce) == 0 || !sigtAllowed(from)) return;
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

// Formats the signal-test reply body "R<nonce>;<rssi>;<snr10>;<hops>" for
// a ping body "P<nonce>". Returns 0 when the ping is malformed or rate
// limited.
int sigtReplyBody(const NodeInfo* from, const ParsedPacket& in, const char* data, size_t dataLen,
                  char* body, size_t cap) {
    if (dataLen < 2 || data[0] != 'P') return 0;
    char nonce[17];
    if (sigtNonce(data + 1, dataLen - 1, nonce) == 0 || !sigtAllowed(from)) return 0;
    int n = snprintf(body, cap, "R%s;%d;%d;%u", nonce, (int)lroundf(in.rssi),
                     (int)lroundf(in.snr * 10), (unsigned)hopsOf(in));
    return (n > 0 && (size_t)n < cap) ? n : 0;
}

// Legacy RAW_CUSTOM signal-test ping from older T-Deck firmware. Returns
// true when the packet was a signal-test frame for us.
bool onSigtDirect(const ParsedPacket& in) {
    uint8_t plain[MAX_PACKET_PAYLOAD];
    const NodeInfo* from = nullptr;
    size_t len = decryptFromPeer(in, plain, &from);
    if (len < 8) return false;
    size_t frameLen = plain[0] | (plain[1] << 8);
    if (frameLen < 8 || frameLen > len || memcmp(plain + 3, "SIGT", 4) != 0) return false;
    char body[48];
    int n = sigtReplyBody(from, in, (const char*)plain + 7, frameLen - 7, body, sizeof(body));
    if (n == 0) return true;
    uint8_t frame[64];
    size_t fl = 7 + (size_t)n;
    frame[0] = fl & 0xFF;
    frame[1] = fl >> 8;
    frame[2] = 0;  // flags: no ACK requested
    memcpy(frame + 3, "SIGT", 4);
    memcpy(frame + 7, body, n);

    PeerState& p = peerFor(from->publicKey);
    const uint8_t* secret = secretFor(p);
    if (!secret) return true;
    MeshPacket pkt;
    pkt.clear();
    pkt.payload[0] = from->publicKey[0];
    pkt.payload[1] = selfHash();
    size_t enc = encryptThenMac(secret, frame, fl, pkt.payload + 2);
    if (enc == 0) return true;
    pkt.payloadLen = 2 + enc;
    // Zero-hop flood: repeaters don't relay RAW_CUSTOM, so this measures
    // the direct radio link only, like the ping.
    pkt.header = makeHeader(RouteType::FLOOD, PayloadType::RAW_CUSTOM);
    g_deferMs = kReplyDelayMs;
    sendOut(pkt);
    g_deferMs = 0;
    return true;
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
// repeater relays it (signal-test direct link).
bool sendEzRequest(PeerState& p, uint8_t type, const uint8_t* data, size_t len, bool zeroHop) {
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
    return sendToPeer(pkt, p, PayloadType::REQ);
}

struct AdminReplyCtx {
    PeerState* peer;
    const ParsedPacket* in;
    uint32_t tag;
};

bool adminReply(const uint8_t* frame, size_t len, void* ctx) {
    auto* c = static_cast<AdminReplyCtx*>(ctx);
    if (len > datagram::kMaxRespData) return false;
    return sendEzResponse(*c->peer, *c->in, c->tag, frame, len);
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
    const NodeInfo* from = nullptr;
    size_t len = decryptFromPeer(in, plain, &from);
    if (len == 0) return false;
    datagram::EzReq rq;
    if (!datagram::parseEzReq(plain, len, rq)) return true;  // upstream type: not served
    if (reqSeen(from->publicKey[0], rq.tag)) return true;
    PeerState& p = peerFor(from->publicKey);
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
            char body[48];
            int n = sigtReplyBody(from, in, (const char*)rq.data + 5, rq.len - 5, body, sizeof(body));
            if (n == 0) break;
            uint8_t frame[64];
            frame[0] = 0;  // flags: no ACK requested
            memcpy(frame + 1, "SIGT", 4);
            memcpy(frame + 5, body, n);
            // Reply zero-hop like the ping, so it measures the direct link.
            g_deferMs = kReplyDelayMs;
            sendEzRequest(p, datagram::kReqCustom, frame, 5 + (size_t)n, true);
            g_deferMs = 0;
            break;
        }
        case datagram::kReqAdmin: {
            AdminReplyCtx ctx{&p, &in, rq.tag};
            homeadmin::onReqFrame(rq.data, rq.len, adminReply, &ctx);
            break;
        }
        default:
            break;
    }
    return true;
}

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
    size_t i = 0;
    f[i++] = RESP_CONTACT_MSG_RECV_V3;
    f[i++] = (uint8_t)(int8_t)(in.snr * 4);
    f[i++] = 0;
    f[i++] = 0;
    memcpy(f + i, from->publicKey, 6); i += 6;
    f[i++] = flood ? encodePathLen(in.pathLen, in.pathHashSize) : 0xFF;
    f[i++] = TXT_TYPE_PLAIN;
    memcpy(f + i, plain, 4); i += 4;
    size_t copy = textLen;
    if (i + copy > kMaxFrame) copy = kMaxFrame - i;
    memcpy(f + i, plain + 5, copy); i += copy;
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
        bool flood = in.routeType == RouteType::FLOOD || in.routeType == RouteType::TRANSPORT_FLOOD;
        uint8_t f[kMaxFrame];
        size_t i = 0;
        f[i++] = RESP_CHANNEL_MSG_RECV_V3;
        f[i++] = (uint8_t)(int8_t)(in.snr * 4);
        f[i++] = 0;
        f[i++] = 0;
        f[i++] = idx;
        f[i++] = flood ? encodePathLen(in.pathLen, in.pathHashSize) : 0xFF;
        f[i++] = TXT_TYPE_PLAIN;
        memcpy(f + i, plain, 4); i += 4;
        size_t copy = textLen;
        if (i + copy > kMaxFrame) copy = kMaxFrame - i;
        memcpy(f + i, plain + 5, copy); i += copy;
        queueOffline(f, i);
        return;
    }
}

// MeshCore packet hook. Returns {handled, rebroadcast}; handled=true stops
// MeshCore from relaying a packet that was addressed to us.
std::pair<bool, bool> onPacket(const ParsedPacket& in) {
    switch (in.payloadType) {
        case PayloadType::TXT_MSG:
            return {onTextMsg(in), false};
        case PayloadType::PATH:
            return {onPath(in), false};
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
        case PayloadType::REQ:
            return {onEzReq(in), false};
        case PayloadType::RAW_CUSTOM:
            // Legacy (pre-REQ) admin frames (admin.h) addressed to this node.
            if (homeadmin::onMeshFrame(in.payload, in.payloadLen)) return {true, false};
            return {onSigtDirect(in), false};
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
        default:
            return {false, false};
    }
}

// ---------------------------------------------------------------------------
// Command handling

void cmdDeviceQuery() {
    uint8_t f[kMaxFrame] = {};
    size_t i = 0;
    f[i++] = RESP_DEVICE_INFO;
    f[i++] = kFirmwareVerCode;
    f[i++] = kMaxContactsReported / 2;
    f[i++] = kMaxChannels;
    i += 4;  // BLE pin: none
    strncpy((char*)f + i, __DATE__, 11); i += 12;
    strncpy((char*)f + i, "Heltec V3 (ezOS home node)", 39); i += 40;
    strncpy((char*)f + i, "ezos-home", 19); i += 20;
    f[i++] = g_mesh->isRepeaterMode() ? 1 : 0;
    f[i++] = 0;  // path_hash_mode: 1-byte hashes
    writeFrame(f, i);
}

void cmdAppStart() {
    const RadioConfig& rc = g_mesh->getRadio()->getConfig();
    uint8_t f[kMaxFrame] = {};
    size_t i = 0;
    f[i++] = RESP_SELF_INFO;
    // adv_type: what this node advertises (repeater while repeating).
    f[i++] = g_mesh->isRepeaterMode() ? 2 : 1;
    f[i++] = (uint8_t)rc.txPower;
    f[i++] = 22;  // SX1262 max
    memcpy(f + i, selfPub(), 32); i += 32;
    i += 8;       // lat/lon: not configured
    f[i++] = 0;   // multi_acks
    f[i++] = 0;   // advert location policy
    f[i++] = 0;   // telemetry modes
    f[i++] = 0;   // manual_add_contacts
    uint32_t freq = (uint32_t)(rc.frequency * 1000.0f + 0.5f);
    uint32_t bw = (uint32_t)(rc.bandwidth * 1000.0f + 0.5f);
    memcpy(f + i, &freq, 4); i += 4;
    memcpy(f + i, &bw, 4); i += 4;
    f[i++] = rc.spreadingFactor;
    f[i++] = rc.codingRate;
    const char* name = g_mesh->getIdentity().getNodeName();
    size_t nl = strnlen(name, kMaxFrame - i);
    memcpy(f + i, name, nl); i += nl;
    writeFrame(f, i);
}

void cmdGetContacts(const uint8_t* cmd, size_t len) {
    uint32_t since = 0;
    if (len >= 5) memcpy(&since, cmd + 1, 4);
    uint32_t count = 0;
    for (const auto& n : g_mesh->getNodes()) {
        if (n.hasPublicKey) count++;
    }
    uint8_t start[5] = {RESP_CONTACTS_START};
    memcpy(start + 1, &count, 4);
    writeFrame(start, 5);
    uint32_t newest = 0;
    for (const auto& n : g_mesh->getNodes()) {
        if (!n.hasPublicKey || n.advertTimestamp <= since) continue;
        writeContact(RESP_CONTACT, n);
        if (n.advertTimestamp > newest) newest = n.advertTimestamp;
    }
    uint8_t end[5] = {RESP_END_OF_CONTACTS};
    memcpy(end + 1, &newest, 4);
    writeFrame(end, 5);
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
    f[0] = RESP_SENT;
    f[1] = flood ? 1 : 0;
    memcpy(f + 2, &expectedAck, 4);
    memcpy(f + 6, &timeout, 4);
    writeFrame(f, sizeof(f));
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
            uint8_t f[5] = {RESP_CURR_TIME};
            uint32_t now = (uint32_t)time(nullptr);
            memcpy(f + 1, &now, 4);
            writeFrame(f, 5);
            return;
        }
        case CMD_SET_DEVICE_TIME:
            if (len >= 5) {
                uint32_t secs;
                memcpy(&secs, cmd + 1, 4);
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
            uint8_t f[11] = {RESP_BATT_AND_STORAGE};
            writeFrame(f, sizeof(f));
            return;
        }
        case CMD_GET_CHANNEL:
            if (len >= 2) {
                uint8_t idx = cmd[1];
                if (idx >= kMaxChannels) { writeErr(ERR_NOT_FOUND); return; }
                uint8_t f[2 + 32 + 16] = {RESP_CHANNEL_INFO, idx};
                memcpy(f + 2, g_channels[idx].name, 32);
                memcpy(f + 34, g_channels[idx].secret, 16);
                writeFrame(f, sizeof(f));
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

void begin(MeshCore* mesh) {
    g_mesh = mesh;
    loadChannels();
    g_mesh->setPacketCallback(onPacket);
}

void startServer() {
    if (g_serverStarted) return;
    g_server.begin();
    g_server.setNoDelay(true);
    g_serverStarted = true;
}

void loop() {
    if (g_mesh) flushDelayed();
    if (!g_serverStarted) return;
    WiFiClient incoming = g_server.accept();
    if (incoming) {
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

}  // namespace companion
