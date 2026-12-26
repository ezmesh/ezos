// Mailbox sync between home nodes over MeshCore, used when the LAN link to
// a peer is down (mesh_link.h). Pure C++ with the HMAC / SHA-256
// primitives injected, so tools/tests/home_link/ runs it on the host.
//
// Frames travel as the payload of a MeshCore RAW_CUSTOM packet (at most
// 184 bytes). All integers are little-endian.
//
//   off  size  field
//   0    2     magic "EM" (0x45 0x4D; admin frames use "EA")
//   2    1     version (1)
//   3    1     type: 3 MBOX_PUT, 4 MBOX_DEL, 5 MBOX_SUM, 6 MBOX_PART,
//              7 MBOX_IDS
//   4    8     sender id (first 8 bytes of the sender's Ed25519 pubkey)
//   12   8     receiver id (same form)
//   20   4     sender boot counter (the LAN link's persisted `link_boot`)
//   24   4     sequence number, strictly increasing per sender boot
//   28   n     payload, n <= 140
//   28+n 16    tag: HMAC-SHA256(mesh key, bytes 0..28+n), truncated
//
// Mesh key = HMAC-SHA256(key = link secret, msg = "ezhome-mesh-v1"). The
// LAN uses "ezhome-link-v2", so a frame from one transport never verifies
// on the other, and the two sides keep separate counters.
//
// Replay: there is no handshake over the mesh. The receiver keeps, per
// peer, the highest boot counter it has accepted (persisted) and a 64-entry
// sliding window over the sequence numbers of that boot. A lower boot
// counter is refused; a higher one is adopted and resets the window.
//
// Payloads (the owner prefix is the first 8 bytes of the owner pubkey; a
// peer serving another owner ignores the frame):
//   MBOX_PUT:  [owner:8][stored at:4][raw MeshCore packet]   (fits whole)
//   MBOX_PART: [xfer:1][index:1][count:1][chunk]  a MBOX_PUT payload too
//              large for one frame, split in at most 2 parts
//   MBOX_DEL:  [owner:8][id:4] x n                (n <= 33)
//   MBOX_SUM:  [owner:8][count:2][digest:8]       digest of the sorted id
//              list; a peer with a different digest answers with IDS
//   MBOX_IDS:  [owner:8][flags:1][lo:4][hi:4][id:4] x n  every id the
//              sender holds in [lo, hi], ascending. flags bit 0: answer
//              with your own IDS. Also sent over the LAN (link frame
//              type 7) when a peer comes back, with more ids per frame.
#pragma once

#include <cstddef>
#include <cstdint>
#include <vector>

#include "link_proto.h"

namespace ezmlink {

constexpr uint8_t kMagic0 = 'E';
constexpr uint8_t kMagic1 = 'M';
constexpr uint8_t kVersion = 1;
constexpr size_t kIdLen = 8;
constexpr size_t kHeaderLen = 28;
constexpr size_t kTagLen = 16;
constexpr size_t kMaxFrame = 184;  // MAX_PACKET_PAYLOAD
constexpr size_t kMaxPayload = kMaxFrame - kHeaderLen - kTagLen;  // 140

constexpr uint8_t kTypePut = 3;
constexpr uint8_t kTypeDel = 4;
constexpr uint8_t kTypeSum = 5;
constexpr uint8_t kTypePart = 6;
constexpr uint8_t kTypeIds = 7;

constexpr size_t kOwnerLen = 8;
constexpr size_t kPutHdr = kOwnerLen + 4;
constexpr size_t kPartHdr = 3;
constexpr size_t kMaxParts = 2;
constexpr size_t kPartChunk = kMaxPayload - kPartHdr;  // 137
// Largest MBOX_PUT payload (12 + 255 raw bytes); 2 parts carry 274.
constexpr size_t kMaxPutPayload = kPutHdr + 255;
constexpr size_t kDelMaxIds = (kMaxPayload - kOwnerLen) / 4;  // 33
constexpr size_t kSumLen = kOwnerLen + 2 + 8;
constexpr size_t kIdsHdr = kOwnerLen + 1 + 4 + 4;
constexpr size_t kIdsMaxMesh = (kMaxPayload - kIdsHdr) / 4;          // 30
constexpr size_t kIdsMaxLan = (ezlink::kMaxPayload - kIdsHdr) / 4;  // 70
constexpr uint8_t kIdsFlagAnswer = 0x01;

using HmacFn = ezlink::HmacFn;
using ShaFn = bool (*)(const uint8_t*, size_t, uint8_t[32]);

bool deriveKey(HmacFn hmac, const uint8_t* secret, size_t secretLen, uint8_t key[32]);

struct Header {
    uint8_t type;
    const uint8_t* sender;    // kIdLen
    const uint8_t* receiver;  // kIdLen
    uint32_t boot;
    uint32_t seq;
};

// Frame length, or 0 if the payload is too large or `cap` too small.
size_t encode(HmacFn hmac, const uint8_t key[32], const Header& h, const uint8_t* payload,
              size_t payloadLen, uint8_t* out, size_t cap);

struct Frame {
    uint8_t type;
    uint8_t sender[kIdLen];
    uint8_t receiver[kIdLen];
    uint32_t boot;
    uint32_t seq;
    const uint8_t* payload;
    size_t payloadLen;
};

enum class Decode { Ok, Short, BadMagic, BadVersion, BadLength, BadTag };
// Cheap check before the HMAC: magic and version.
bool looksLikeFrame(const uint8_t* buf, size_t len);
Decode decode(HmacFn hmac, const uint8_t key[32], const uint8_t* buf, size_t len, Frame& out);

// Per-peer replay state: highest accepted boot plus a window over its
// sequence numbers.
class Replay {
public:
    enum class Verdict { Ok, OldBoot, Replay };
    // `adoptedBoot` is set true when the frame moved the peer to a newer
    // boot (the caller persists boot()).
    Verdict check(uint32_t boot, uint32_t seq, bool& adoptedBoot);
    void restore(uint32_t boot) { _boot = boot; _win.reset(); }
    uint32_t boot() const { return _boot; }

private:
    uint32_t _boot = 0;
    ezlink::ReplayWindow _win;
};

// Token bucket in frames per minute (the LAN bucket counts per second).
class MinuteBucket {
public:
    MinuteBucket(uint32_t perMin, uint32_t burst) : _perMin(perMin), _burst(burst) {}
    bool canTake(uint32_t nowMs, uint32_t n = 1);
    bool take(uint32_t nowMs, uint32_t n = 1);

private:
    void refill(uint32_t nowMs);
    uint32_t _perMin;
    uint32_t _burst;
    uint64_t _micro = 0;  // tokens * 60000
    uint32_t _last = 0;
    bool _init = false;
};

// Splits a MBOX_PUT payload into frame payloads: one MBOX_PUT, or two
// MBOX_PART. Returns the number of frames (0 if too large).
struct Piece {
    uint8_t type;
    uint8_t data[kMaxPayload];
    size_t len;
};
size_t splitPut(const uint8_t* put, size_t len, uint8_t xfer, Piece out[kMaxParts]);

// Joins MBOX_PART frames of one peer. A transfer that is not completed
// within the timeout, or is replaced by a new xfer id, is dropped.
class Reassembler {
public:
    // Returns true when `out` / `outLen` hold a complete MBOX_PUT payload.
    bool add(const uint8_t* part, size_t len, uint32_t nowMs, uint8_t* out, size_t& outLen);
    static constexpr uint32_t kTimeoutMs = 120 * 1000;
    uint32_t dropped() const { return _dropped; }

private:
    bool _active = false;
    uint8_t _xfer = 0;
    uint8_t _count = 0;
    uint8_t _have = 0;  // bitmask of parts present
    uint32_t _started = 0;
    size_t _len[kMaxParts] = {};
    uint8_t _buf[kMaxParts][kPartChunk];
    uint32_t _dropped = 0;
};

// Digest of a sorted id list: first 8 bytes of SHA-256 over the ids
// (4 bytes LE each). An empty list hashes to all zero.
void digest(ShaFn sha, const std::vector<uint32_t>& sortedIds, uint8_t out[8]);

// One chunk of a peer's id list, covering [lo, hi].
struct IdsChunk {
    uint8_t flags;
    uint32_t lo;
    uint32_t hi;
    std::vector<uint32_t> ids;
};
// Payload of an IDS chunk starting at `from`: the ids of `sortedIds` that
// are >= from, at most `maxIds`. `next` receives the next start, and
// `last` true when this chunk reaches 0xFFFFFFFF.
size_t encodeIds(const uint8_t owner[kOwnerLen], uint8_t flags, const std::vector<uint32_t>& sortedIds,
                 uint32_t from, size_t maxIds, uint8_t* out, size_t cap, uint32_t& next, bool& last);
bool decodeIds(const uint8_t* p, size_t len, IdsChunk& out);

// Reconciliation of one received chunk against our state:
//   toPut: ids we hold in [lo, hi] that the peer did not list
//   toDel: ids the peer listed that we deleted (tombstones)
// An id the peer holds and we neither hold nor deleted is left alone: the
// peer pushes it when it processes our list.
void reconcile(const std::vector<uint32_t>& mineSorted, bool (*tombstoned)(uint32_t, void*), void* ctx,
               const IdsChunk& chunk, std::vector<uint32_t>& toPut, std::vector<uint32_t>& toDel);

// Recently deleted ids (ring, RAM only). Stops a stale copy from being
// put back by a peer that missed the delete.
class Tombstones {
public:
    static constexpr size_t kCap = 128;
    void add(uint32_t id);
    bool has(uint32_t id) const;
    size_t count() const { return _n; }

private:
    uint32_t _ids[kCap] = {};
    size_t _n = 0;
    size_t _next = 0;
};

// Fallback decision for one peer.
//   Lan:   the peer is live on the LAN; mailbox frames go over UDP.
//   Grace: the LAN went quiet; changes are queued, nothing is sent yet.
//   Mesh:  the LAN has been quiet for kQuietMs and the LAN looks down
//          (our WiFi down, the test switch `link lanoff`, or the peer
//          missing from mDNS), or quiet for kHardQuietMs whatever mDNS
//          says. Queued changes go over the mesh.
//   Off:   mesh fallback disabled, or the peer's pubkey is unknown.
enum class Mode { Off, Lan, Grace, Mesh };
const char* modeName(Mode m);

struct FallbackInput {
    uint32_t now;
    uint32_t lanLastRx;  // millis of the last LAN frame, 0 = never
    uint32_t since;      // millis to count from when never heard (boot)
    bool lanLive;
    bool lanUsable;      // WiFi up and the LAN link not switched off
    bool listed;         // seen in mDNS recently
    bool meshEnabled;
    bool peerKnown;
};
constexpr uint32_t kQuietMs = 5 * 60 * 1000;
constexpr uint32_t kHardQuietMs = 10 * 60 * 1000;
Mode decide(const FallbackInput& in);

// Pending changes for a peer that is not live on the LAN.
class Pending {
public:
    static constexpr size_t kMaxPut = 32;
    static constexpr size_t kMaxDel = 64;
    void put(uint32_t id);
    void del(uint32_t id);
    // A put that the peer already has (it sent the same id) is dropped.
    void forget(uint32_t id);
    void clear();
    bool empty() const { return _put.empty() && _del.empty() && !_overflow; }
    // Set when a queue was full: a full reconcile (SUM) is needed.
    bool overflow() const { return _overflow; }
    void clearOverflow() { _overflow = false; }
    // Takes up to `max` delete ids.
    std::vector<uint32_t> takeDels(size_t max);
    bool takePut(uint32_t& id);
    size_t size() const { return _put.size() + _del.size(); }

private:
    std::vector<uint32_t> _put;
    std::vector<uint32_t> _del;
    bool _overflow = false;
};

}  // namespace ezmlink
