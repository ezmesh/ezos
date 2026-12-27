#pragma once

// MeshCore REQ / RESPONSE datagram codec (payload types 0x00 / 0x01) and
// the ezOS request types carried inside them. Pure byte handling: no
// crypto, no hardware headers, so tools/fuzz/fuzz_datagram.cpp can build
// it on the host. Encryption is the shared DM envelope (MeshCore
// Utils::encryptThenMAC: AES-128-ECB with the first 16 bytes of the
// X25519 secret, zero padded, prefixed by a 2-byte truncated
// HMAC-SHA256 keyed with all 32 bytes).
//
// On air (upstream Mesh::createDatagram, ripplebiz/MeshCore src/Mesh.cpp):
//   payload  = [dest_hash:1][src_hash:1][MAC:2][ciphertext:16*k]
//   REQ plaintext       = [timestamp:4 LE][request bytes]
//   RESPONSE plaintext  = [reflected timestamp:4 LE][response bytes]
// Upstream request types occupy the first request byte: 0x00 login ..
// 0x09 unsubscribe (examples/simple_repeater, simple_sensor,
// companion_radio). Stock firmware answers only the types it knows and
// returns nothing for the rest, so ezOS uses 0xE0..0xEF.
//
// ezOS request plaintext:   [tag:4 LE][type:1 0xE0..0xEF][len:1][data:len]
// ezOS response plaintext:  [tag:4 LE][len:1][data:len]
// The explicit length survives AES-ECB zero padding, which upstream
// leaves on the plaintext.
//
// Multi-part replies (dual request transport, lua/services/dual_req.lua):
// an optional trailer follows the data, after `len`. Older parsers stop at
// `len` and treat the trailer as padding, and the padding itself is zeros,
// so a trailer byte of 0 means "no trailer".
//   REQ trailer   [ext:1][mask:2 LE if ext & kReqExtMask]
//                 ext bit0 (kReqExtMulti): the requester reassembles a
//                 reply split over several RESPONSEs. Without it the
//                 responder must answer with one RESPONSE.
//                 ext bit1 (kReqExtMask): re-request of the parts set in
//                 mask (bit i = part i) of the reply to the same data.
//   RESPONSE trailer  [kRespExtPart:1][idx:1][total:1]
//                 one part of a reply split into `total` (<= kMaxParts)
//                 RESPONSEs of the same request. Sent only to requesters
//                 that set kReqExtMulti; then every reply carries it, even
//                 a single part.

#include <cstddef>
#include <cstdint>

namespace datagram {

constexpr size_t kEnvelopeHdr = 2;   // dest_hash + src_hash
constexpr size_t kMacSize = 2;
constexpr size_t kBlock = 16;
constexpr size_t kMaxPayload = 184;  // MAX_PACKET_PAYLOAD
// Largest plaintext that still fits once padded to whole AES blocks.
constexpr size_t kMaxPlain = ((kMaxPayload - kEnvelopeHdr - kMacSize) / kBlock) * kBlock;  // 176

constexpr uint8_t kEzTypeFirst = 0xE0;
constexpr uint8_t kEzTypeLast = 0xEF;
constexpr uint8_t kReqCustom = 0xE0;  // services/custom_packets frame: [flags:1][subtype:4][data]
constexpr uint8_t kReqCaps = 0xE1;    // capability probe, answered with a caps record
constexpr uint8_t kReqAdmin = 0xE2;   // home-node admin frame (src/home/admin_proto.h)
constexpr uint8_t kReqMeta = 0xE3;    // hidden DM meta payload (reaction, read receipt, live location)

constexpr size_t kReqHdr = 6;   // tag + type + len
constexpr size_t kRespHdr = 5;  // tag + len
constexpr size_t kMaxReqData = kMaxPlain - kReqHdr;    // 170
constexpr size_t kMaxRespData = kMaxPlain - kRespHdr;  // 171

constexpr uint8_t kReqExtMulti = 0x01;
constexpr uint8_t kReqExtMask = 0x02;
constexpr uint8_t kRespExtPart = 0x01;
constexpr size_t kRespPartTrailer = 3;
constexpr size_t kMaxParts = 16;
// Reply bytes per part: one RESPONSE minus the part trailer.
constexpr size_t kMaxPartData = kMaxRespData - kRespPartTrailer;  // 168
constexpr size_t kMaxMultiReply = kMaxParts * kMaxPartData;        // 2688

// Capability record (response to kReqCaps):
//   [proto:1][features:4 LE][version_len:1][version ASCII]
constexpr uint8_t kCapsProto = 1;
constexpr uint32_t kFeatCustom = 0x01;   // custom_packets over REQ
constexpr uint32_t kFeatMeta = 0x02;     // kReqMeta
constexpr uint32_t kFeatAdmin = 0x04;    // home-node admin over REQ
constexpr uint32_t kFeatHomeNode = 0x08; // headless home node
constexpr size_t kMaxVersion = 32;

struct Envelope {
    uint8_t dest;
    uint8_t src;
    const uint8_t* sealed;  // MAC + ciphertext
    size_t sealedLen;
};

struct EzReq {
    uint32_t tag;
    uint8_t type;
    const uint8_t* data;
    size_t len;
};

struct EzResp {
    uint32_t tag;
    const uint8_t* data;
    size_t len;
};

struct Caps {
    uint8_t proto;
    uint32_t features;
    char version[kMaxVersion + 1];  // printable ASCII, NUL terminated
};

// Splits a REQ / RESPONSE / TXT_MSG / PATH payload. False when the sealed
// part is not a MAC plus whole AES blocks.
bool parseEnvelope(const uint8_t* p, size_t n, Envelope& out);

// Plaintext codecs. build* return the byte count written, 0 on overflow.
// parse* accept trailing zero padding and reject everything else that is
// malformed (wrong type range, length past the buffer).
size_t buildEzReq(uint32_t tag, uint8_t type, const uint8_t* data, size_t len, uint8_t* out,
                  size_t cap);
bool parseEzReq(const uint8_t* plain, size_t n, EzReq& out);
size_t buildEzResp(uint32_t tag, const uint8_t* data, size_t len, uint8_t* out, size_t cap);
bool parseEzResp(const uint8_t* plain, size_t n, EzResp& out);

// REQ trailer (see above). multi / mask are false / 0 when absent;
// mask 0 with multi means "every part".
struct ReqExt {
    bool multi;
    uint16_t mask;
};
ReqExt parseReqExt(const uint8_t* plain, size_t n, const EzReq& rq);
// Builds a REQ with a trailer. mask != 0 adds kReqExtMask. 0 on overflow.
size_t buildEzReqExt(uint32_t tag, uint8_t type, const uint8_t* data, size_t len, bool multi,
                     uint16_t mask, uint8_t* out, size_t cap);

// Number of parts for a reply of len bytes (at least 1), 0 when it needs
// more than kMaxParts.
size_t partCount(size_t len);
// RESPONSE plaintext carrying part idx of total: the reply bytes
// [idx * kMaxPartData, +kMaxPartData) of `reply` (replyLen bytes in all).
size_t buildEzRespPart(uint32_t tag, const uint8_t* reply, size_t replyLen, size_t idx,
                       uint8_t* out, size_t cap);
struct RespPart {
    bool present;  // false: a plain single RESPONSE
    uint8_t idx;
    uint8_t total;
};
RespPart parseRespPart(const uint8_t* plain, size_t n, const EzResp& r);

// version is truncated to kMaxVersion and must be printable ASCII.
size_t buildCaps(uint32_t features, const char* version, uint8_t* out, size_t cap);
bool parseCaps(const uint8_t* p, size_t n, Caps& out);

}  // namespace datagram
