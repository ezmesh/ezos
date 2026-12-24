#pragma once

// Meshtastic LoRa wire format: modem presets, frequency slots, the radio
// header, channel keys and hashes, AES-CTR framing, and the few protobuf
// messages ezOS reads and writes (Data, User, Position, Routing ack).
//
// Pure code, no hardware or Lua headers, so the host test
// (tools/tests/meshtastic/) and the fuzzer (tools/fuzz/fuzz_meshtastic.cpp)
// build it. The cipher is passed in as a function so the firmware uses
// PSA and the host test OpenSSL.
//
// Written against meshtastic/firmware eaaaa1b and meshtastic/protobufs
// 7369328; each function names the upstream code it mirrors.
//
// PKI direct messages (Curve25519 + AES-CCM, header channel byte 0) are
// framed here; the X25519 step and the key store live in the binding.
// Not implemented: AEAD channels (use_aead) and rebroadcasting. ezOS is
// an end node on a Meshtastic mesh: it never repeats a packet.

#include <cstddef>
#include <cstdint>

namespace mt {

constexpr size_t kHeaderLen = 16;      // MESHTASTIC_HEADER_LENGTH
constexpr size_t kMaxFrame = 255;      // MAX_LORA_PAYLOAD_LEN
constexpr size_t kMaxBody = kMaxFrame - kHeaderLen;
constexpr uint32_t kBroadcast = 0xFFFFFFFFu;  // NODENUM_BROADCAST
constexpr uint32_t kNumReserved = 10;  // NUM_RESERVED, src/mesh/NodeDB.cpp
constexpr uint8_t kDefaultHopLimit = 3;  // HOP_RELIABLE

// meshtastic/portnums.proto
constexpr uint32_t kPortText = 1;
constexpr uint32_t kPortPosition = 3;
constexpr uint32_t kPortNodeInfo = 4;
constexpr uint32_t kPortRouting = 5;

// ---- Modem presets and frequency slots ----

// modemPresetToParams() in src/mesh/MeshRadio.h. `name` is what
// DisplayFormatters::getModemPresetDisplayName() returns; the default
// channel is named after its preset.
struct Preset {
    const char* name;
    float bwKhz;
    uint8_t sf;
    uint8_t cr;  // 4/cr
};

// RDEF() rows in src/mesh/RadioInterface.cpp. Only regions whose profile
// has zero spacing and padding (PROFILE_STD / PROFILE_EU868) are listed.
struct Region {
    const char* name;
    float startMhz;
    float endMhz;
};

extern const Preset kPresets[];
extern const size_t kPresetCount;
extern const Region kRegions[];
extern const size_t kRegionCount;

const Preset* findPreset(const char* name);
const Region* findRegion(const char* name);

// hash() in src/mesh/RadioInterface.cpp (djb2, 32-bit wrapping).
uint32_t djb2(const char* text);

struct Slot {
    uint32_t slot;   // 1-based, as Meshtastic's "frequency slot" setting
    uint32_t count;  // slots in the region at this bandwidth
    float mhz;       // centre frequency
};

// RadioInterface::frequencySlotCount(), resolveFrequencySlot() and the
// frequency line in applyModemConfig(). An empty or null channel name is
// the default channel, which hashes the preset name. False when the
// region is narrower than the preset's bandwidth.
bool frequencySlot(const Region& region, const Preset& preset, const char* channelName, Slot& out);

// ---- Radio header ----

// PacketHeader in src/mesh/RadioInterface.h: 16 bytes, little-endian.
struct Header {
    uint32_t to = kBroadcast;
    uint32_t from = 0;
    uint32_t id = 0;
    uint8_t hopLimit = 0;   // flags bits 0-2
    bool wantAck = false;   // flags bit 3
    bool viaMqtt = false;   // flags bit 4
    uint8_t hopStart = 0;   // flags bits 5-7
    uint8_t channel = 0;    // channel hash
    uint8_t nextHop = 0;
    uint8_t relayNode = 0;
};

bool parseHeader(const uint8_t* frame, size_t len, Header& out);
void writeHeader(const Header& h, uint8_t out[kHeaderLen]);

// getHopsAway() in src/mesh/NodeDB.cpp: hop_start - hop_limit, or -1 when
// it cannot be known (hop_start 0 from a sender without the Data bitfield,
// i.e. firmware before 2.3, or hop_start below hop_limit).
int hopsAway(const Header& h, bool hasBitfield);

// ---- Channel keys ----

// Channels::getKey(): the AES key for a configured PSK. Returns the key
// length written to `key`: 0 (no encryption), 16 or 32. A 1-byte PSK is an
// index into the public default-key family; short keys are zero-padded.
// PSKs longer than 32 bytes are rejected (returns 0 and sets ok false).
size_t expandPsk(const uint8_t* psk, size_t pskLen, uint8_t key[32], bool* ok = nullptr);

// Channels::hashFor() for a non-AEAD channel: XOR of the name bytes and
// the key bytes. This is the header's channel byte.
uint8_t channelHash(const char* name, const uint8_t* key, size_t keyLen);

// True for the keys Channels::isDefaultKey...() treats as public: every
// 1-byte index expansion of the default key.
bool isPublicKey(const uint8_t* key, size_t keyLen);

// CryptoEngine::initNonce() with extraNonce 0:
// [packet id:4 LE][0:4][from:4 LE][block counter:4 = 0].
void nonce(uint32_t packetId, uint32_t from, uint8_t out[16]);

// AES-CTR over `len` bytes with a 16 or 32-byte key and a 16-byte IV whose
// last 4 bytes are the big-endian block counter. in and out may alias.
typedef bool (*CtrFn)(const uint8_t* key, size_t keyLen, const uint8_t iv[16],
                      const uint8_t* in, uint8_t* out, size_t len);

// ---- Protobuf messages ----

// meshtastic.Data (mesh.proto). `payload` points into the buffer parsed.
struct Data {
    uint32_t portnum = 0;
    const uint8_t* payload = nullptr;
    size_t payloadLen = 0;
    bool wantResponse = false;
    uint32_t dest = 0;
    uint32_t source = 0;
    uint32_t requestId = 0;
    uint32_t replyId = 0;
    uint32_t emoji = 0;
    bool hasBitfield = false;
    uint32_t bitfield = 0;
};

// False for anything that is not a well-formed Data message with a
// non-zero portnum. This is also how a wrong key shows after decryption.
bool parseData(const uint8_t* buf, size_t len, Data& out);
// Returns bytes written, 0 if it does not fit.
size_t buildData(const Data& d, uint8_t* out, size_t cap);

// meshtastic.User. Strings are NUL-terminated copies, truncated to the
// upstream field sizes; bytes are not sanitised.
struct User {
    char id[17] = {0};         // "!%08x"
    char longName[41] = {0};
    char shortName[6] = {0};
    uint32_t hwModel = 0;
    uint32_t role = 0;
    bool hasPublicKey = false; // sender can take PKI direct messages
    uint8_t publicKey[32] = {0};  // User.public_key (field 8), X25519
};
bool parseUser(const uint8_t* buf, size_t len, User& out);
size_t buildUser(const User& u, uint8_t* out, size_t cap);

// meshtastic.Position, the fields ezOS shows. Degrees = value * 1e-7.
struct Position {
    bool hasLat = false, hasLon = false, hasAlt = false;
    int32_t latI = 0, lonI = 0, altM = 0;
    uint32_t time = 0;
};
bool parsePosition(const uint8_t* buf, size_t len, Position& out);

// meshtastic.Routing { error_reason = NONE }: the payload of an ACK.
size_t buildRoutingAck(uint8_t* out, size_t cap);

// ---- Frames ----

struct Channel {
    const char* name;      // "" is not valid here: pass the preset name
    const uint8_t* key;    // expanded key
    size_t keyLen;         // 0, 16 or 32
};

// Decrypt the body of `frame` with the first channel whose hash matches
// the header and whose key yields a Data message. `plain` receives the
// decrypted body (cap >= kMaxBody) and `data.payload` points into it.
// Returns the channel index, or -1.
int openFrame(const uint8_t* frame, size_t len, const Header& h,
              const Channel* channels, size_t count, CtrFn ctr,
              uint8_t* plain, Data& data);

// Build header + encrypted Data. `h.channel` is filled from the channel.
// Returns the frame length, 0 if it does not fit or the cipher failed.
size_t sealFrame(Header h, const Channel& ch, const Data& data, CtrFn ctr,
                 uint8_t* out, size_t cap);

// ---- PKI direct messages ----

// MESHTASTIC_PKC_OVERHEAD: 8-byte CCM tag + 4-byte extra nonce after the
// ciphertext.
constexpr size_t kPkiOverhead = 12;

// CryptoEngine::initNonce(from, id, extraNonce), first 13 bytes (the CCM
// nonce): [packet id:4 LE][extra nonce:4 LE][from:4 LE][0].
void pkiNonce(uint32_t packetId, uint32_t from, uint32_t extraNonce, uint8_t out[13]);

// AES-256-CCM with a 13-byte nonce, 8-byte tag and no associated data
// (aes_ccm_ae / aes_ccm_ad in upstream). encrypt: in -> out plus tag.
// decrypt: in + tag -> out, false when the tag does not verify. in and
// out do not alias.
typedef bool (*CcmFn)(bool encrypt, const uint8_t key[32], const uint8_t nonce[13],
                      const uint8_t* in, size_t len, uint8_t* out, uint8_t tag[8]);

// encryptCurve25519(): header with channel byte 0, then
// Data encrypted under `key` (SHA-256 of the X25519 shared secret), the
// tag and `extraNonce` (LE). Returns the frame length, 0 on failure.
size_t sealPkiFrame(Header h, const uint8_t key[32], uint32_t extraNonce, const Data& data,
                    CcmFn ccm, uint8_t* out, size_t cap);

// decryptCurve25519() + the Data parse in Router::perhapsDecode(). `plain`
// needs kMaxBody bytes; data.payload points into it.
bool openPkiFrame(const uint8_t* frame, size_t len, const Header& h, const uint8_t key[32],
                  CcmFn ccm, uint8_t* plain, Data& data);

// ---- Duplicates ----

// PacketHistory in upstream keys packets by (sender, id). A flooded
// packet arrives once per repeater in range; only the first copy counts.
class Dedup {
public:
    // True when (from, id) was already recorded; records it otherwise.
    bool seen(uint32_t from, uint32_t id);
    void clear();
private:
    static constexpr size_t kSize = 64;
    struct Entry { uint32_t from; uint32_t id; };
    Entry _ring[kSize] = {};
    size_t _next = 0;
    size_t _used = 0;
};

}  // namespace mt
