// Remote control over WiFi (issue #320): handshake, record layer and
// paired-host list. Pure C++ with the crypto primitives injected, so the
// fuzz harness (tools/fuzz/fuzz_remote_wifi.cpp) and the host tests
// (tools/tests/remote_wifi/) build it without ESP-IDF, and
// tools/remote/ez_remote_wifi.py mirrors it.
//
// Transport: one TCP connection on port 5003. Everything on the socket
// is a record: [len:2 LE][body:len], 1 <= len <= kMaxRecord.
//
// Handshake (cleartext records):
//   C -> S  HELLO   "ER" 0x01 0x01 [mode:1][host pub:32][client nonce:16]
//                   mode 0 = session, 1 = pair
//   S -> C  HELLO   "ER" 0x01 0x02 [device pub:32][server nonce:16]
// The device answers only when the host key is paired (mode 0) or the
// pairing window is open (mode 1); otherwise it closes the connection
// without a byte, so a scanner learns nothing.
//
// Keys: shared = X25519(host, device), the MeshCore ECDH between the two
// Ed25519 keys (the same shared secret DMs and the home-node admin use).
//   okm = SHA-256("ezremote-v1" || shared || host pub || device pub ||
//                 client nonce || server nonce)
//   host->device key = okm[0..16], device->host key = okm[16..32]
// The server nonce is fresh per connection, so frames recorded from an
// earlier session never decrypt in a new one.
//
// After the handshake every record body is AES-128-GCM:
//   body = ciphertext || tag:16, AAD = the 2-byte length prefix,
//   nonce = direction:4 ("C2S\0" / "S2C\0") || counter:8 LE.
// Both sides count records per direction from 0, so a replayed,
// dropped, reordered or modified record fails the tag check and the
// device drops the connection.
//
// Session mode: the plaintext of all records, concatenated, is exactly
// the USB remote byte stream ([CMD:1][LEN:2][PAYLOAD] requests,
// [STATUS:1][LEN:4][DATA] responses). Record boundaries carry no meaning.
//
// Pair mode: the client nonce in HELLO is a commitment,
// pairCommit(reveal), to 16 random bytes the host keeps back. The host's
// first sealed record is "PAIR" || reveal (proves it holds the private key
// and opens the commitment). Both sides show
// confirmCode(device pub, host pub, server nonce, reveal); the user
// accepts on the device, which answers "OK" (host stored) or "NO" and
// closes. The host commits before it sees the server nonce and the
// device picks the server nonce before it sees the reveal, so neither
// side, nor anyone relaying between them, can choose the code.
#pragma once

#include <cstddef>
#include <cstdint>

namespace ezremote {

constexpr uint16_t kPort = 5003;

constexpr uint8_t kMagic0 = 'E';
constexpr uint8_t kMagic1 = 'R';
constexpr uint8_t kVersion = 1;
constexpr uint8_t kTypeHelloC = 1;
constexpr uint8_t kTypeHelloS = 2;

constexpr uint8_t kModeSession = 0;
constexpr uint8_t kModePair = 1;

constexpr size_t kNonceLen = 16;  // handshake nonces
constexpr size_t kTagLen = 16;
constexpr size_t kHelloCLen = 4 + 1 + 32 + kNonceLen;  // 53
constexpr size_t kHelloSLen = 4 + 32 + kNonceLen;      // 52
// Largest plaintext in one sealed record.
constexpr size_t kMaxPlain = 4096;
constexpr size_t kMaxRecord = kMaxPlain + kTagLen;

struct Crypto {
    bool (*sha256)(const uint8_t* data, size_t len, uint8_t out[32]);
    // AES-128-GCM with a 12-byte nonce; the 16-byte tag is appended to /
    // expected after the ciphertext.
    bool (*gcmEncrypt)(const uint8_t key[16], const uint8_t nonce[12], const uint8_t* aad,
                       size_t aadLen, const uint8_t* pt, size_t ptLen, uint8_t* out);
    bool (*gcmDecrypt)(const uint8_t key[16], const uint8_t nonce[12], const uint8_t* aad,
                       size_t aadLen, const uint8_t* ct, size_t ctLen, uint8_t* out);
};

struct HelloC {
    uint8_t mode;
    uint8_t hostPub[32];
    uint8_t nonce[kNonceLen];
};

// Parses a client HELLO record body. False if malformed.
bool parseHelloC(const uint8_t* body, size_t len, HelloC& out);
size_t buildHelloC(const HelloC& h, uint8_t* out, size_t cap);
// Server HELLO body (no length prefix).
size_t buildHelloS(const uint8_t devPub[32], const uint8_t nonce[kNonceLen], uint8_t* out,
                   size_t cap);
bool parseHelloS(const uint8_t* body, size_t len, uint8_t devPub[32],
                 uint8_t nonce[kNonceLen]);

struct SessionKeys {
    uint8_t c2s[16];
    uint8_t s2c[16];
};

bool deriveKeys(const Crypto& c, const uint8_t shared[32], const uint8_t hostPub[32],
                const uint8_t devPub[32], const uint8_t clientNonce[kNonceLen],
                const uint8_t serverNonce[kNonceLen], SessionKeys& out);

// Pair-mode commitment: SHA-256("ezremote-pair-c1" || reveal)[0..16].
bool pairCommit(const Crypto& c, const uint8_t reveal[kNonceLen], uint8_t out[kNonceLen]);

// 6-digit pairing code: big-endian first 4 bytes of
// SHA-256("ezremote-pair-v2" || device pub || host pub || server nonce ||
// reveal) mod 1000000.
uint32_t confirmCode(const Crypto& c, const uint8_t devPub[32], const uint8_t hostPub[32],
                     const uint8_t serverNonce[kNonceLen], const uint8_t reveal[kNonceLen]);

// Reassembles [len:2][body] records from a byte stream.
class RecordReader {
public:
    // Consumes bytes until one record is complete (ready()) or data runs
    // out. Returns the number of bytes consumed. Does nothing while a
    // record is ready or after an error; call next() to continue.
    size_t feed(const uint8_t* data, size_t len);
    bool ready() const { return _state == State::Ready; }
    bool error() const { return _state == State::Error; }
    const uint8_t* body() const { return _buf; }
    size_t bodyLen() const { return _len; }
    // Drops the ready record and waits for the next one.
    void next();
    void reset();

private:
    enum class State { Len0, Len1, Body, Ready, Error };
    State _state = State::Len0;
    size_t _len = 0;
    size_t _pos = 0;
    uint8_t _buf[kMaxRecord];
};

// One direction of the sealed record layer.
class Channel {
public:
    Channel() = default;
    void init(const Crypto* c, const uint8_t key[16], bool clientToServer);
    // Writes [len:2][ct][tag] to out. Returns bytes written or 0.
    size_t seal(const uint8_t* plain, size_t plainLen, uint8_t* out, size_t cap);
    // Opens one record body (without the length prefix). Any failure is
    // permanent: the counter no longer matches the peer's.
    bool open(const uint8_t* body, size_t bodyLen, uint8_t* plain, size_t& plainLen);
    uint64_t counter() const { return _ctr; }
    void wipe();

private:
    void nonce(uint8_t out[12]) const;
    const Crypto* _c = nullptr;
    uint8_t _key[16] = {};
    uint8_t _dir[4] = {};
    uint64_t _ctr = 0;
    bool _dead = true;
};

// Paired hosts, persisted by the device as one NVS blob:
// [count:1] then count x [host pub:32].
constexpr size_t kMaxHosts = 4;
constexpr size_t kHostBlobLen = 1 + kMaxHosts * 32;

class HostList {
public:
    size_t count() const { return _count; }
    const uint8_t* at(size_t i) const { return _pub[i]; }
    bool contains(const uint8_t pub[32]) const;
    // Adds a key; no-op if present. False when full.
    bool add(const uint8_t pub[32]);
    bool remove(size_t i);
    void clear() { _count = 0; }
    size_t serialize(uint8_t out[kHostBlobLen]) const;
    bool deserialize(const uint8_t* buf, size_t len);

private:
    uint8_t _pub[kMaxHosts][32] = {};
    size_t _count = 0;
};

// True for IPv4 addresses (host byte order: a.b.c.d = a << 24 | ...)
// in the private and link-local ranges: 10/8, 172.16/12, 192.168/16,
// 169.254/16.
bool isLanAddress(uint32_t addr);

}  // namespace ezremote
