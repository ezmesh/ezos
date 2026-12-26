// LAN link wire format between home nodes (issue #185, phase 5). Pure C++
// with the HMAC primitive injected, so tools/tests/home_link/ can run it on
// the host against OpenSSL.
//
// Frames travel as UDP datagrams. All integers are little-endian.
//
//   off  size  field
//   0    4     magic "EZHL"
//   4    1     version (2)
//   5    1     type: 1 = HELLO, 2 = PACKET, 3 = MBOX_PUT, 4 = MBOX_DEL,
//              7 = MBOX_IDS
//   6    8     sender id (first 8 bytes of the sender's Ed25519 pubkey)
//   14   8     receiver id (same form; all zero in a bootstrap HELLO)
//   22   8     sender session (random, new on every boot of the sender)
//   30   8     receiver session (the receiver's current session as the
//              sender last learned it; all zero in a bootstrap HELLO)
//   38   4     sequence number, strictly increasing per sender session
//              (starts at 1 on every boot)
//   42   2     payload length
//   44   n     payload
//   44+n 16    tag: HMAC-SHA256(link key, bytes 0..44+n), truncated
//
// Link key = HMAC-SHA256(key = shared secret, msg = "ezhome-link-v2").
//
// The tag covers the receiver id and both sessions, so a frame is only
// valid for one receiver during one boot of each side. Version 1 frames
// (no receiver or session fields) are rejected; both nodes must run v2.
//
// Handshake: a node that does not know a peer's id and session yet (just
// booted, or found it via mDNS) sends a bootstrap HELLO. A bootstrap HELLO
// is never adopted (it could be a recording); it only prompts the peer to
// answer with an addressed HELLO. A peer's session is adopted from an
// addressed HELLO, and only when its boot counter is higher than that of
// the session adopted before, so an older session cannot be brought back.
// Frames carrying a stale receiver session are dropped and answered with
// an addressed HELLO so the sender learns the current session.
//
// HELLO payload:  [pubkey:32][boot counter:4][name:0..16]
// PACKET payload: [rssi:i16 dBm][snr:i8 quarter-dB][flags:1][raw MeshCore packet]
//                 flags bit 0 = originated by the sender (not heard over RF)
//
// Nothing in the format assumes a LAN: the same frames could cross a
// tunnel between two homes later.
#pragma once

#include <cstddef>
#include <cstdint>

namespace ezlink {

constexpr uint8_t kVersion = 2;
constexpr size_t kIdLen = 8;
constexpr size_t kTagLen = 16;
constexpr size_t kSessionLen = 8;
constexpr size_t kHeaderLen = 44;
// HELLO payload: pubkey + boot counter, then the name.
constexpr size_t kHelloMinLen = 36;
constexpr size_t kMaxPayload = 300;
constexpr size_t kMaxFrame = kHeaderLen + kMaxPayload + kTagLen;

constexpr uint8_t kTypeHello = 1;
constexpr uint8_t kTypePacket = 2;
// Mailbox sharing (mailbox.h). Payloads:
//   MBOX_PUT: [owner pubkey prefix:8][stored at unix:4][raw MeshCore packet]
//   MBOX_DEL: [owner pubkey prefix:8][id:4] x n
//   MBOX_IDS: id list for reconciliation when a peer comes back; same
//             payload as the mesh MBOX_IDS frame (mesh_link_proto.h)
constexpr uint8_t kTypeMboxPut = 3;
constexpr uint8_t kTypeMboxDel = 4;
constexpr uint8_t kTypeMboxIds = 7;

constexpr uint8_t kPacketFlagLocal = 0x01;
constexpr size_t kPacketMetaLen = 4;

using HmacFn = bool (*)(const uint8_t* key, size_t keyLen, const uint8_t* data, size_t len,
                        uint8_t out[32]);

bool deriveKey(HmacFn hmac, const uint8_t* secret, size_t secretLen, uint8_t key[32]);

// Addressing of one frame. A null receiver / receiverSession encodes as
// all zero (bootstrap HELLO).
struct Header {
    uint8_t type;
    const uint8_t* sender;          // kIdLen
    const uint8_t* receiver;        // kIdLen or null
    const uint8_t* senderSession;   // kSessionLen
    const uint8_t* receiverSession; // kSessionLen or null
    uint32_t seq;
};

// Returns the frame length, or 0 if it doesn't fit `cap` or the payload is
// too large.
size_t encode(HmacFn hmac, const uint8_t key[32], const Header& h, const uint8_t* payload,
              size_t payloadLen, uint8_t* out, size_t cap);

struct Frame {
    uint8_t type;
    uint8_t sender[kIdLen];
    uint8_t receiver[kIdLen];
    uint8_t senderSession[kSessionLen];
    uint8_t receiverSession[kSessionLen];
    uint32_t seq;
    const uint8_t* payload;  // points into the decoded buffer
    size_t payloadLen;
};

enum class Decode { Ok, Short, BadMagic, BadVersion, BadLength, BadTag };

// Checks framing and the tag (constant-time compare). `out` is only valid
// when Decode::Ok is returned.
Decode decode(HmacFn hmac, const uint8_t key[32], const uint8_t* buf, size_t len, Frame& out);

// Boot counter from a HELLO payload. False if the payload is too short.
bool helloBoot(const Frame& f, uint32_t& boot);

// Sliding replay window over the last 64 sequence numbers of one sender
// session. Accepts each sequence number once; rejects anything older than
// the window.
class ReplayWindow {
public:
    bool accept(uint32_t seq);
    void reset() { _init = false; _max = 0; _bits = 0; }
    bool started() const { return _init; }
    uint32_t highest() const { return _max; }

private:
    bool _init = false;
    uint32_t _max = 0;
    uint64_t _bits = 0;  // bit i set = (_max - i) seen
};

enum class Accept {
    Ok,             // deliver the frame
    Bootstrap,      // bootstrap HELLO: answer with an addressed HELLO, nothing else
    WrongReceiver,  // addressed to another node
    StaleSession,   // addressed to an earlier boot of this node: answer with a HELLO
    OldSession,     // HELLO from a session not newer than the adopted one
    NoSession,      // data frame from a session that was not adopted (yet)
    Malformed,      // HELLO payload too short
    Replay,         // sequence number already seen or too old
};

// Receiver-side state for one peer: the adopted sender session, its boot
// counter and the replay window for it. Lives in RAM only: after this node
// reboots its own session changes, which invalidates every earlier frame.
class PeerSession {
public:
    Accept check(const Frame& f, const uint8_t selfId[kIdLen],
                 const uint8_t selfSession[kSessionLen]);
    bool adopted() const { return _have; }
    const uint8_t* session() const { return _session; }
    uint32_t boot() const { return _boot; }
    void reset() { _have = false; _boot = 0; _win.reset(); }

private:
    bool _have = false;
    uint8_t _session[kSessionLen] = {};
    uint32_t _boot = 0;
    ReplayWindow _win;
};

const char* acceptName(Accept a);

// Token bucket: `ratePerSec` tokens per second, at most `burst` stored.
class TokenBucket {
public:
    TokenBucket(uint32_t ratePerSec, uint32_t burst) : _rate(ratePerSec), _burst(burst) {}
    bool take(uint32_t nowMs);

private:
    uint32_t _rate;
    uint32_t _burst;
    uint32_t _milliTokens = 0;
    uint32_t _last = 0;
    bool _init = false;
};

}  // namespace ezlink
