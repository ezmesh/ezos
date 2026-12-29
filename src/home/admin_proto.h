// Home-node admin protocol (issue #185, phase 3). Pure C++ with the
// crypto primitives injected, so tools/tests/home_link/ can run it on the
// host against OpenSSL and tools/home/ezhome.py can mirror it.
//
// The same frames travel as UDP datagrams to port 5002 on the LAN and as
// the data of an ezOS REQ (type 0xE2, src/mesh/datagram.h) over the mesh,
// with replies in the matching RESPONSE. All integers
// are little-endian.
//
// Every frame starts with a 4-byte header: "EA", version (1), type.
//
//   INFO_REQ  (1)  [hdr:4]                       unauthenticated discovery
//   INFO_RESP (2)  [hdr:4][node pubkey:32][flags:1][name_len:1][name]
//                  flags: bit0 paired, bit1 pairing window open,
//                         bit2 repeater on, bit3 owner away
//   REQ       (3)  [hdr:4][to:4][from:8][counter:8][nonce:12][ct][tag:16]
//   RESP      (4)  [hdr:4][to:8][from:4][counter:8][nonce:12][ct][tag:16]
//   PAIR_REQ  (5)  [hdr:4][to:4][from pubkey:32][counter:8][nonce:12][ct][tag:16]
//
// to / from are prefixes of the Ed25519 public keys (node: 4 bytes,
// admin: 8 bytes). REQ / PAIR_REQ plaintext is a command line ("status",
// "name Attic", ...). RESP plaintext is [status:1][body]; RESP echoes the
// request counter.
//
// Authentication and secrecy: AES-128-GCM with
//   key = SHA-256("ezhome-admin-v1" || X25519(admin, node))[0..16]
// where X25519 is the MeshCore ECDH between the two Ed25519 identities
// (the same shared secret DMs use). The header up to the nonce is the
// AAD. Only the holder of the admin's or the node's private key can
// produce a valid tag, so a valid REQ proves the admin key; PAIR_REQ
// carries the full public key because the node does not know it yet.
// Nonces are 12 random bytes per frame (hardware RNG).
//
// Replay protection: the counter must be strictly greater than the last
// accepted counter for that admin key (stored in NVS on the node).
// Clients use max(last used + 1, unix time in ms). A stale counter gets
// a RESP with status kStReplay whose body is the node's last counter
// (8 bytes), so a client whose counter store was lost can resync.
//
// Duplicates: a client that gets no answer over one transport (LAN) sends
// the very same frame over the other (mesh, lua/services/dual_req.lua),
// and asks again for missing parts of a multi-part mesh reply. The node
// keeps the sealed RESP of the last few accepted requests (ReplyCache) and
// answers a repeat of exactly that (admin, counter) within
// kReplyCacheMs with the same bytes, without running the command again.
// Any other stale counter still gets kStReplay.
#pragma once

#include <cstddef>
#include <cstdint>

namespace ezadmin {

constexpr uint8_t kMagic0 = 'E';
constexpr uint8_t kMagic1 = 'A';
constexpr uint8_t kVersion = 1;

constexpr uint8_t kTypeInfoReq = 1;
constexpr uint8_t kTypeInfoResp = 2;
constexpr uint8_t kTypeReq = 3;
constexpr uint8_t kTypeResp = 4;
constexpr uint8_t kTypePairReq = 5;

constexpr size_t kHdrLen = 4;
constexpr size_t kNodeIdLen = 4;
constexpr size_t kAdminIdLen = 8;
constexpr size_t kNonceLen = 12;
constexpr size_t kTagLen = 16;
// Header (AAD) + nonce for REQ and RESP: 4 + 4 + 8 + 8 = 24, + 12.
constexpr size_t kReqAadLen = kHdrLen + kNodeIdLen + kAdminIdLen + 8;
constexpr size_t kPairAadLen = kHdrLen + kNodeIdLen + 32 + 8;
constexpr size_t kRespAadLen = kHdrLen + kAdminIdLen + kNodeIdLen + 8;
constexpr size_t kReqOverhead = kReqAadLen + kNonceLen + kTagLen;    // 52
constexpr size_t kPairOverhead = kPairAadLen + kNonceLen + kTagLen;  // 76
constexpr size_t kRespOverhead = kRespAadLen + kNonceLen + kTagLen;  // 52

// Largest plaintext either side accepts (fits a LAN datagram).
constexpr size_t kMaxPlain = 1200;
constexpr size_t kMaxFrame = kPairOverhead + kMaxPlain;
// Mesh frames ride in one ezOS REQ / RESPONSE (datagram::kMaxRespData).
constexpr size_t kMeshMaxFrame = 171;

constexpr uint8_t kFlagPaired = 0x01;
constexpr uint8_t kFlagPairWindow = 0x02;
constexpr uint8_t kFlagRepeat = 0x04;
constexpr uint8_t kFlagAway = 0x08;

// RESP status byte.
constexpr uint8_t kStOk = 0;
constexpr uint8_t kStErr = 1;       // body: ASCII reason
constexpr uint8_t kStReplay = 2;    // body: last accepted counter (8 bytes)
constexpr uint8_t kStPending = 3;   // pairing: body = 6-digit confirm code
constexpr uint8_t kStDenied = 4;    // body: ASCII reason

struct Crypto {
    bool (*sha256)(const uint8_t* data, size_t len, uint8_t out[32]);
    // AES-128-GCM, 16-byte tag appended to / expected after the ciphertext.
    bool (*gcmEncrypt)(const uint8_t key[16], const uint8_t nonce[12], const uint8_t* aad,
                       size_t aadLen, const uint8_t* pt, size_t ptLen, uint8_t* out);
    bool (*gcmDecrypt)(const uint8_t key[16], const uint8_t nonce[12], const uint8_t* aad,
                       size_t aadLen, const uint8_t* ct, size_t ctLen, uint8_t* out);
};

// key = SHA-256("ezhome-admin-v1" || shared)[0..16]
bool deriveKey(const Crypto& c, const uint8_t shared[32], uint8_t key[16]);

// Pairing (commit-then-reveal, so neither side can steer the code):
//   1. client -> PAIR_REQ "pair c <commit hex>", commit = pairCommit(Nc),
//      Nc = 16 random bytes kept by the client.
//   2. node   -> kStPending "n <Nn hex>", Nn = 16 random bytes drawn after
//      the commit arrived (sealed to the client's key).
//   3. client -> PAIR_REQ "pair r <Nc hex>"; the node checks the commit.
//   4. node   -> kStPending "<6 digits>" and shows the same code.
// Both sides display confirmCode(nodePub, adminPub, Nn, Nc). A client
// commits before it sees Nn and the node picks Nn before it sees Nc, so
// an intermediary would have to match the code blind (1 in 10^6).
// A bare "pair" from a key that is already listed still answers
// "paired owner" / "paired admin".
constexpr size_t kPairNonceLen = 16;

// SHA-256("ezhome-pair-c1" || clientNonce)
bool pairCommit(const Crypto& c, const uint8_t clientNonce[kPairNonceLen], uint8_t out[32]);

// Big-endian first 4 bytes of SHA-256("ezhome-pair-v2" || node pub ||
// admin pub || node nonce || client nonce), mod 1000000.
uint32_t confirmCode(const Crypto& c, const uint8_t nodePub[32], const uint8_t adminPub[32],
                     const uint8_t nodeNonce[kPairNonceLen],
                     const uint8_t clientNonce[kPairNonceLen]);

// Returns the frame type, or 0 if the header is not an admin frame.
uint8_t frameType(const uint8_t* buf, size_t len);

struct Request {
    uint8_t type;            // kTypeReq or kTypePairReq
    uint8_t to[kNodeIdLen];
    uint8_t from[kAdminIdLen];
    const uint8_t* fromPub;  // PAIR_REQ only, points into the frame
    uint64_t counter;
};

// Parses the cleartext part of a REQ / PAIR_REQ. Returns false if the
// frame is malformed.
bool parseRequestHeader(const uint8_t* buf, size_t len, Request& out);

// Decrypts a REQ / PAIR_REQ with `key`. plain must hold len bytes;
// plainLen receives the plaintext length.
bool openRequest(const Crypto& c, const uint8_t key[16], const uint8_t* buf, size_t len,
                 uint8_t* plain, size_t& plainLen);

// Builds a REQ (fromPub == nullptr) or PAIR_REQ (fromPub = full admin
// public key, `from` ignored). Returns the frame length or 0.
size_t sealRequest(const Crypto& c, const uint8_t key[16], const uint8_t to[kNodeIdLen],
                   const uint8_t from[kAdminIdLen], const uint8_t* fromPub, uint64_t counter,
                   const uint8_t nonce[kNonceLen], const uint8_t* plain, size_t plainLen,
                   uint8_t* out, size_t cap);

struct Response {
    uint8_t to[kAdminIdLen];
    uint8_t from[kNodeIdLen];
    uint64_t counter;
};

bool parseResponseHeader(const uint8_t* buf, size_t len, Response& out);
bool openResponse(const Crypto& c, const uint8_t key[16], const uint8_t* buf, size_t len,
                  uint8_t* plain, size_t& plainLen);
size_t sealResponse(const Crypto& c, const uint8_t key[16], const uint8_t to[kAdminIdLen],
                    const uint8_t from[kNodeIdLen], uint64_t counter,
                    const uint8_t nonce[kNonceLen], const uint8_t* plain, size_t plainLen,
                    uint8_t* out, size_t cap);

// Authorised admin keys, persisted by the node as one NVS blob:
// [count:1] then per entry [pubkey:32][role:1][last counter:8 LE].
// The first key paired is an owner. Owners may add, remove, promote and
// demote other keys and unpair the node; there can be several owners,
// but never zero while paired. The first owner in list order is the
// primary owner: the mailbox stores DMs addressed to it.
// The cap was 4 before several owners were allowed; a blob written by
// that firmware (count <= 4) loads unchanged. Older firmware rejects a
// blob holding more than 4 keys and comes up unpaired.
constexpr uint8_t kRoleOwner = 1;
constexpr uint8_t kRoleAdmin = 2;
constexpr size_t kMaxAdmins = 8;
constexpr size_t kAdminRecLen = 41;
constexpr size_t kAdminBlobLen = 1 + kMaxAdmins * kAdminRecLen;

struct AdminEntry {
    uint8_t pub[32];
    uint8_t role;
    uint64_t counter;
};

class AdminList {
public:
    size_t count() const { return _count; }
    const AdminEntry& at(size_t i) const { return _e[i]; }
    bool paired() const { return _count > 0; }
    // Primary owner: the first entry with the owner role.
    const AdminEntry* owner() const;
    size_t ownerCount() const;
    // Matches on the 8-byte id (public key prefix).
    AdminEntry* findById(const uint8_t id[kAdminIdLen]);
    AdminEntry* findByPub(const uint8_t pub[32]);
    // Adds a key (no-op if present). Returns false when full.
    bool add(const uint8_t pub[32], uint8_t role);
    // Removes the key with this id. Fails for an unknown id and for the
    // last remaining owner.
    bool removeById(const uint8_t id[kAdminIdLen]);
    // Sets the role of the key with this id. Fails for an unknown id, a
    // bad role, and when it would demote the last remaining owner.
    bool setRole(const uint8_t id[kAdminIdLen], uint8_t role);
    // Moves the owner with this id to the front of the list, making it
    // the primary owner. Fails for an unknown id or a non-owner.
    bool makePrimary(const uint8_t id[kAdminIdLen]);
    void clear() { _count = 0; }
    // Replay check: accepts and records counter if > the stored one.
    static bool acceptCounter(AdminEntry& e, uint64_t counter);

    size_t serialize(uint8_t out[kAdminBlobLen]) const;
    bool deserialize(const uint8_t* buf, size_t len);

private:
    AdminEntry _e[kMaxAdmins] = {};
    size_t _count = 0;
};

// Sealed replies of recently accepted requests, by (admin id, counter).
// Pure: time is passed in (millis), so the host tests can drive it.
constexpr size_t kReplyCacheSlots = 3;
constexpr uint32_t kReplyCacheMs = 120 * 1000;

class ReplyCache {
public:
    // Stores a copy of `frame` (dropped when longer than kMaxFrame),
    // replacing the oldest slot.
    void put(const uint8_t id[kAdminIdLen], uint64_t counter, const uint8_t* frame, size_t len,
             uint32_t now);
    // The cached frame for (id, counter) if stored within kReplyCacheMs.
    const uint8_t* find(const uint8_t id[kAdminIdLen], uint64_t counter, uint32_t now,
                        size_t& len) const;
    void clear();

private:
    struct Slot {
        bool used = false;
        uint8_t id[kAdminIdLen];
        uint64_t counter = 0;
        uint32_t at = 0;
        uint16_t len = 0;
        uint8_t frame[kMaxFrame];
    };
    Slot _s[kReplyCacheSlots];
    size_t _next = 0;
};

}  // namespace ezadmin
