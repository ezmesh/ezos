// LAN link wire format between home nodes (issue #185, phase 5). Pure C++
// with the HMAC primitive injected, so tools/tests/home_link/ can run it on
// the host against OpenSSL.
//
// Frames travel as UDP datagrams. All integers are little-endian.
//
//   off  size  field
//   0    4     magic "EZHL"
//   4    1     version (1)
//   5    1     type: 1 = HELLO, 2 = PACKET, 3 = MBOX_PUT, 4 = MBOX_DEL
//   6    8     sender id (first 8 bytes of the sender's Ed25519 pubkey)
//   14   4     sequence number, strictly increasing per sender
//   18   2     payload length
//   20   n     payload
//   20+n 16    tag: HMAC-SHA256(link key, bytes 0..20+n), truncated
//
// Link key = HMAC-SHA256(key = shared secret, msg = "ezhome-link-v1").
//
// HELLO payload:  [pubkey:32][name:0..16]
// PACKET payload: [rssi:i16 dBm][snr:i8 quarter-dB][flags:1][raw MeshCore packet]
//                 flags bit 0 = originated by the sender (not heard over RF)
//
// Nothing in the format assumes a LAN: the same frames could cross a
// tunnel between two homes later.
#pragma once

#include <cstddef>
#include <cstdint>

namespace ezlink {

constexpr uint8_t kVersion = 1;
constexpr size_t kIdLen = 8;
constexpr size_t kTagLen = 16;
constexpr size_t kHeaderLen = 20;
constexpr size_t kMaxPayload = 300;
constexpr size_t kMaxFrame = kHeaderLen + kMaxPayload + kTagLen;

constexpr uint8_t kTypeHello = 1;
constexpr uint8_t kTypePacket = 2;
// Mailbox sharing (mailbox.h). Payloads:
//   MBOX_PUT: [owner pubkey prefix:8][stored at unix:4][raw MeshCore packet]
//   MBOX_DEL: [owner pubkey prefix:8][id:4] x n
constexpr uint8_t kTypeMboxPut = 3;
constexpr uint8_t kTypeMboxDel = 4;

constexpr uint8_t kPacketFlagLocal = 0x01;
constexpr size_t kPacketMetaLen = 4;

using HmacFn = bool (*)(const uint8_t* key, size_t keyLen, const uint8_t* data, size_t len,
                        uint8_t out[32]);

bool deriveKey(HmacFn hmac, const uint8_t* secret, size_t secretLen, uint8_t key[32]);

// Returns the frame length, or 0 if it doesn't fit `cap` or the payload is
// too large.
size_t encode(HmacFn hmac, const uint8_t key[32], uint8_t type, const uint8_t sender[kIdLen],
              uint32_t seq, const uint8_t* payload, size_t payloadLen, uint8_t* out, size_t cap);

struct Frame {
    uint8_t type;
    uint8_t sender[kIdLen];
    uint32_t seq;
    const uint8_t* payload;  // points into the decoded buffer
    size_t payloadLen;
};

enum class Decode { Ok, Short, BadMagic, BadVersion, BadLength, BadTag };

// Checks framing and the tag (constant-time compare). `out` is only valid
// when Decode::Ok is returned.
Decode decode(HmacFn hmac, const uint8_t key[32], const uint8_t* buf, size_t len, Frame& out);

// Sliding replay window over the last 64 sequence numbers of one sender.
// Accepts each sequence number once; rejects anything older than the
// window.
// A floor (restored from flash after a reboot) rejects every sequence
// number at or below it, so frames captured before the reboot do not
// replay into the fresh window.
class ReplayWindow {
public:
    bool accept(uint32_t seq);
    void reset() { _init = false; _max = 0; _bits = 0; _floor = 0; _hasFloor = false; }
    void setFloor(uint32_t floor) { _floor = floor; _hasFloor = true; }
    // Highest accepted sequence number (valid once anything was accepted).
    bool started() const { return _init; }
    uint32_t highest() const { return _max; }

private:
    uint32_t _floor = 0;
    bool _hasFloor = false;
    bool _init = false;
    uint32_t _max = 0;
    uint64_t _bits = 0;  // bit i set = (_max - i) seen
};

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
