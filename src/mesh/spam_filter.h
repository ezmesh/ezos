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
//
// Channel rules (sender name and text, RuleList) are separate from the
// mode: whenever one exists, a GRP_TXT this node can decrypt (a channel
// key was registered with setChanKeys) whose sender or body matches is not
// relayed (Verdict::Name), in every mode including Off. GRP_TXT carries
// no sender key; the name is the plain text before ": " in the payload,
// so these rules are the only way to single out one channel sender.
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
    Name,
    Count
};
const char* verdictName(Verdict v);

constexpr size_t kMaxEntries = 32;
constexpr size_t kBuckets = 32;
constexpr size_t kBucketKey = 4;

// Channel message rules (GRP_TXT only, never DMs). A message matches when
// any name rule matches its sender or any text rule matches its body.
//
// Name rule: 1..kMaxNameLen printable ASCII bytes, no leading or trailing
// space. "Name" matches a sender whose name, with surrounding whitespace
// removed, equals it (ASCII case ignored). "Name#" matches "Name"
// followed by one or more digits ("Robin#" matches "Robin629 " but not
// "Robin" or "Robinson1").
//
// Text rule: 1..kMaxTextLen printable ASCII bytes, no leading or trailing
// space, at least two characters other than '*' and space, at most two
// '*' (any run of characters). Matches anywhere in the folded body; a rule
// in double quotes ("word") must start and end on word boundaries. The
// body is folded first (foldText): ASCII lowercased, Latin-1 letters
// written as UTF-8 reduced to their base letter, every other non-ASCII
// character removed, so accents and emoji do not slip a phrase past a rule.
constexpr size_t kMaxNames = 32;
constexpr size_t kMaxNameLen = 24;
constexpr size_t kMaxTexts = 32;
constexpr size_t kMaxTextLen = 32;
enum class RuleKind : uint8_t { Name = 0, Text = 1 };
bool validNameRule(const char* rule, size_t len);
bool validTextRule(const char* rule, size_t len);
bool nameRuleMatches(const char* rule, size_t ruleLen, const char* name, size_t nameLen);
// `folded` must come from foldText.
bool textRuleMatches(const char* rule, size_t ruleLen, const char* folded, size_t foldedLen);
// Writes the folded form of UTF-8 `in` to out (at most cap bytes, never
// longer than the input); returns its length.
size_t foldText(const char* in, size_t len, char* out, size_t cap);

class RuleList {
public:
    explicit RuleList(RuleKind kind = RuleKind::Name) : _kind(kind) {}
    RuleKind kind() const { return _kind; }
    size_t capacity() const { return _kind == RuleKind::Name ? kMaxNames : kMaxTexts; }
    bool valid(const char* rule, size_t len) const;
    // Re-adding a rule (any case) keeps one copy. False when invalid or full.
    bool add(const char* rule, size_t len);
    bool remove(const char* rule, size_t len);
    void clear() { _n = 0; }
    size_t count() const { return _n; }
    const char* at(size_t i) const { return _r[i]; }
    // Index of the first rule matching `s` (a sender name for name rules,
    // a raw message body for text rules), or -1.
    int match(const char* s, size_t len) const;

private:
    int find(const char* rule, size_t len) const;
    RuleKind _kind;
    char _r[kMaxTexts][kMaxTextLen + 1] = {};
    size_t _n = 0;
};
using NameRules = RuleList;

// Sender name and body of a decrypted GRP_TXT plaintext
// ([ts:4][type:1][name: text], zero padded): both point into `plain`.
// False when there is no "name: " part.
bool channelSender(const uint8_t* plain, size_t len, const char*& name, size_t& nameLen);
bool channelParts(const uint8_t* plain, size_t len, const char*& name, size_t& nameLen,
                  const char*& body, size_t& bodyLen);

// A channel key the filter may use to read GRP_TXT senders while relaying.
struct ChanKey {
    uint8_t hash;        // first byte of SHA-256(key)
    uint8_t key[16];
};
constexpr size_t kMaxChanKeys = 16;
// Verifies the 2-byte MAC and decrypts [mac:2][ciphertext] with a 16-byte
// channel key; returns the plaintext length, 0 on failure. Injected so the
// filter stays free of crypto headers (MeshCore installs the real one).
using ChanDecryptFn = size_t (*)(const uint8_t key[16], const uint8_t* in, size_t len, uint8_t* out);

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

    RuleList& names() { return _names; }
    const RuleList& names() const { return _names; }
    RuleList& texts() { return _texts; }
    const RuleList& texts() const { return _texts; }
    // True when a name rule matches `name` or a text rule matches `body`.
    bool chanRuleHit(const char* name, size_t nameLen, const char* body, size_t bodyLen) const;
    // Channel keys used to read GRP_TXT sender names; replaces the set.
    void setChanKeys(const ChanKey* keys, size_t n);
    size_t chanKeyCount() const { return _nKeys; }
    void setDecrypt(ChanDecryptFn fn) { _decrypt = fn; }
    // 0 when a GRP_TXT this node can decrypt matches a name or text rule,
    // -1 otherwise (not GRP_TXT, no key, no rules, no match).
    int nameRuleHit(const MeshPacket& p) const;

    // Persisted form: config + list. Counters, buckets and the trusted set
    // are runtime state. Returns bytes written, 0 if cap is too small.
    // Format: ["SF" ver=1][mode][chan][flags bit0=malformed][advBurst]
    // [advRefillS:2 LE][srcBurst][srcPerMin][n] then n x
    // [keyLen | 0x80 if allow][expires:4 LE][key:keyLen].
    // ver=2 (written only when there are channel rules, so older firmware
    // still reads a blob without them) appends [names] then names x
    // [len][rule bytes], then [texts] and texts x [len][rule bytes].
    static constexpr size_t kMaxBlob = 12 + kMaxEntries * (1 + 4 + PUB_KEY_SIZE) + 1 +
                                       kMaxNames * (1 + kMaxNameLen) + 1 + kMaxTexts * (1 + kMaxTextLen);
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
    RuleList _names{RuleKind::Name};
    RuleList _texts{RuleKind::Text};
    ChanKey _keys[kMaxChanKeys] = {};
    size_t _nKeys = 0;
    ChanDecryptFn _decrypt = nullptr;
};

// Minimum payload length for a packet type, 0 when there is no fixed part.
size_t minPayload(uint8_t payloadType);

// The filter MeshCore consults. One per firmware image.
Filter& instance();

}  // namespace spam
