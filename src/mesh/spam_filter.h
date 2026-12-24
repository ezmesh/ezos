// Relay spam filter: decides whether a packet this node is about to repeat
// (FLOOD rebroadcast or DIRECT forward) may go out. Used by MeshCore in
// repeater mode, so it covers the home node and the T-Deck charging
// repeater alike. It never sees packets we originate (those are not
// relayed) and never stops local handling: a packet addressed to us is
// still decrypted and shown, only the repeat is dropped.
//
// Free of Arduino headers so tools/tests/spam_filter/ and the binding
// harness compile it on the host. Time comes in as arguments.
//
// What a repeater can attribute (everything else is ciphertext):
//   ADVERT                     full signed pubkey (payload[0..32])
//   REQ/RESPONSE/TXT_MSG/PATH  dest_hash payload[0], src_hash payload[1]
//                              (1-byte pubkey prefixes, so they collide)
//   ANON_REQ                   dest_hash payload[0], sender pubkey [1..33]
//   GRP_TXT/GRP_DATA           only the channel hash; the sender is inside
//                              the ciphertext. The path's first entry is the
//                              first relay, not the sender.
//   ACK, TRACE, CONTROL, ...   nothing
//
// Rules, in order (first match drops):
//   1. malformed  payload shorter than its type's fixed header (on by
//                 default; every receiver would discard it anyway)
//   2. list       block mode: ADVERT pubkey, src_hash, or first path hop
//                 matches a block entry. allow mode: the packet must be
//                 attributable to an allowed or trusted node
//   3. advert rate  token bucket per ADVERT pubkey (on by default)
//   4. source rate  token bucket per src_hash / first path hop (off)
// See the "Relay spam filter" section in CLAUDE.md for the reasoning.
#pragma once

#include <cstddef>
#include <cstdint>
#include <cstring>

#include "packet.h"

namespace spam {

enum class Mode : uint8_t { Off = 0, Block = 1, Allow = 2 };
// Allow mode only: which channel (GRP_TXT / GRP_DATA) floods to relay.
enum class ChanPolicy : uint8_t { All = 0, None = 1, FirstHop = 2 };

enum class Verdict : uint8_t {
    Pass = 0,
    Malformed,
    Blocked,
    NotAllowed,
    AdvertRate,
    SourceRate,
    Count
};
const char* verdictName(Verdict v);

constexpr size_t kMaxEntries = 32;
constexpr size_t kBuckets = 32;
constexpr size_t kBucketKey = 4;

struct Entry {
    uint8_t key[PUB_KEY_SIZE];  // pubkey or pubkey prefix (path hash)
    uint8_t keyLen;             // 32 = full pubkey, 1..3 = hash prefix
    bool allow;                 // allow-list entry (else block-list)
    uint32_t expires;           // unix seconds, 0 = permanent
};

struct Config {
    Mode mode = Mode::Off;
    ChanPolicy chan = ChanPolicy::All;
    bool dropMalformed = true;
    // ADVERTs per pubkey: `advertBurst` at once, then one per
    // `advertRefillS` seconds. 0 burst disables the rule.
    uint8_t advertBurst = 4;
    uint16_t advertRefillS = 600;
    // Relayed packets per source (src_hash, else first path hop):
    // `srcBurst` at once, then `srcPerMin` per minute. 0 disables (default).
    uint8_t srcBurst = 0;
    uint8_t srcPerMin = 20;
};

struct Counters {
    uint32_t checked = 0;
    uint32_t dropped[(size_t)Verdict::Count] = {};
};

class Filter {
public:
    Config& config() { return _cfg; }
    const Config& config() const { return _cfg; }
    const Counters& counters() const { return _ctr; }
    void resetCounters() { _ctr = Counters(); }

    // Decide on one relay. nowMs drives the token buckets; nowUnix (0 when
    // the clock is unset) expires timed list entries. Counts the verdict.
    Verdict check(const MeshPacket& p, uint32_t nowMs, uint32_t nowUnix);

    // List management. key may be 1..3 bytes (path hash) or 32 (pubkey).
    // Re-adding a key replaces its entry. hours = 0 is permanent; a timed
    // entry needs nowUnix (returns false while the clock is unset).
    bool add(const uint8_t* key, size_t keyLen, bool allow, uint32_t hours, uint32_t nowUnix);
    bool remove(const uint8_t* key, size_t keyLen);
    void clear(bool allow);
    size_t count() const { return _n; }
    size_t count(bool allow) const;
    const Entry& at(size_t i) const { return _e[i]; }
    // Drop timed entries that have run out. Returns how many went.
    size_t expire(uint32_t nowUnix);

    // Trusted nodes (owner, admins, contacts...): always allowed in allow
    // mode, and their 1-byte hash is never blocked through src_hash or
    // path matching unless the full pubkey is itself on the block list.
    // Bitmap of first pubkey bytes; replaces the previous set.
    void setTrusted(const uint8_t bitmap[32]) { memcpy(_trusted, bitmap, 32); }
    void trustHash(uint8_t h) { _trusted[h >> 3] |= (uint8_t)(1u << (h & 7)); }
    bool isTrusted(uint8_t h) const { return _trusted[h >> 3] & (1u << (h & 7)); }
    size_t trustedCount() const;

    // Persisted form: config + list. Counters, buckets and the trusted set
    // are runtime state. Returns bytes written, 0 if cap is too small.
    // Format: ["SF" ver=1][mode][chan][flags bit0=malformed][advBurst]
    // [advRefillS:2 LE][srcBurst][srcPerMin][n] then n x
    // [keyLen | 0x80 if allow][expires:4 LE][key:keyLen].
    static constexpr size_t kMaxBlob = 12 + kMaxEntries * (1 + 4 + PUB_KEY_SIZE);
    size_t serialize(uint8_t* out, size_t cap) const;
    // Replaces config and list; leaves both untouched on a bad blob.
    bool deserialize(const uint8_t* in, size_t len);

private:
    struct Bucket {
        uint8_t key[kBucketKey];
        uint32_t milliTokens;
        uint32_t lastMs;
        bool used;
    };

    Verdict decide(const MeshPacket& p, uint32_t nowMs, uint32_t nowUnix);
    const Entry* match(bool allow, const uint8_t* key, size_t keyLen, uint32_t nowUnix) const;
    bool hashListed(bool allow, uint8_t h, uint32_t nowUnix) const;
    // True when any active block entry matching `key` applies. A full-key
    // entry applies when `fullKeyHits` is true; a shorter entry applies
    // when `shortHits` is true. Every entry is checked, so a short entry
    // cannot hide a full-key one (or the reverse) that would have matched.
    bool blockHit(const uint8_t* key, size_t keyLen, bool fullKeyHits, bool shortHits,
                  uint32_t nowUnix) const;
    bool take(uint8_t tag, const uint8_t* key, size_t keyLen, uint32_t burst, uint32_t refillMs,
              uint32_t nowMs);

    Config _cfg;
    Counters _ctr;
    Entry _e[kMaxEntries] = {};
    size_t _n = 0;
    uint8_t _trusted[32] = {};
    Bucket _b[kBuckets] = {};
};

// Minimum payload length for a packet type, 0 when there is no fixed part.
size_t minPayload(uint8_t payloadType);

// The filter MeshCore consults. One per firmware image.
Filter& instance();

}  // namespace spam
