// Pure logic for the home node's LAN logging push and HTTP send API
// (issue #576). No Arduino or hardware headers, so
// tools/tests/home_api/ can run all of it on the host.
//
// Logging (lan_log.cpp): channel messages and DMs the node can decrypt
// become Events in a fixed RAM ring (drop oldest when full). The loop
// task encodes the oldest events as a JSON array and a worker task POSTs
// it; on success the ring drops everything up to the last sequence number
// that was sent, so events pushed meanwhile are kept even if the ring
// wrapped.
//
//   [{"type":"chan","channel":"#x","from":"bob","text":"hi","ts":1700000000,
//     "rssi":-80,"snr":5.25,"hops":1,"id":"a1b2c3d4","node":"home-a"},
//    {"type":"dm","to":"logbot","from":"bob","from_key":"a1b2c3d4e5f6",...}]
//
// id is the mailbox id (first 4 bytes of SHA-256 over the MeshCore
// payload, as 8 hex digits), identical on every node that heard the
// packet, so a receiver can drop duplicates from two home nodes.
//
// Heard-node observations (`log nodes on`) are a third kind, sent on the
// first sighting of a node and on fresh ADVERTs (NodeRate below):
//
//   {"type":"node","key":"<64 hex pubkey>","name":"bob","role":1,
//    "adv_ts":1700000000,"sig_valid":true,"via_lan":false,
//    "path":"a1b2","path_hash_size":1,"lat":52.1,"lon":4.3,
//    "ts":1700000000,"rssi":-80,"snr":5.25,"hops":2,"id":"..","node":".."}
//
// lat/lon are present only when the ADVERT carried a location; id is the
// mailbox id of the ADVERT payload, so the same ADVERT heard by two home
// nodes has the same id.
//
// Interval statistics (`log stats on`, stats_proto.h) are a fourth kind,
// one per 5 minutes:
//
//   {"type":"stats","dur":300,"up":86400,"rx":40,"tx":12,"relay":9,
//    "lan_rx":3,"lan_tx":5,"dup":17,"lan_supp":1,"malformed":0,"crc":2,
//    "rx_air_ms":5200,"tx_air_ms":1400,"duty":0.467,"types":[16 counts],
//    "heap":120000,"heap_min":90000,"noise_n":290,"noise_min":-121.5,
//    "noise_avg":-117.2,"noise_max":-104.0,"ts":1700000300,...}
//
// Counts are for the interval of `dur` seconds that ended at `ts` (unix,
// 0 while the clock is unset) and `up` seconds of uptime. types[i] counts
// received packets of MeshCore payload type i. duty is tx airtime as a
// percentage of the interval. The noise_* members (dBm, RSSI of the
// empty channel, sampled once a second) are left out when no sample was
// taken. fl_none / fl_known / fl_unknown count the floods first heard
// over RF in the interval by scope (see scope above). rssi / snr / hops
// / id are 0.
//
// Traffic attribution (`log stats on`, traffic_proto.h) is a fifth kind,
// sent when a stats interval closes, split into parts of at most 24 rows:
//
//   {"type":"traffic","dur":300,"up":86400,"part":0,"parts":2,"overflow":0,
//    "rows":[[18,163,4],[52,7,9],...],"chans":{"a3":"#ops"},"ts":1700000300,...}
//
// Each row is [kind << 4 | payload type, hash byte, count] for the
// interval of `dur` seconds that ended at `ts` (kinds in
// traffic_proto.h). chans names the channel hashes among the rows that
// belong to channels configured on this node. overflow counts packets
// that did not fit the node's table. dur / up / ts match the stats event
// of the same interval.
//
// Anonymous requests (ANON_REQ, also `log stats on`) are a sixth kind,
// sent with the traffic events, at most 8 rows per part:
//
//   {"type":"anon","dur":300,"up":86400,"part":0,"parts":1,"overflow":0,
//    "rows":[["a1b2c3d4e5f60718","5e",12],...],"ts":1700000300,...}
//
// Each row is [first 8 bytes of the sender's public key, dest hash,
// count].
//
// Every pushed event also carries "seq" (per boot, starting at 1, no
// gaps in what the node produced) and "boot" (a counter in NVS, bumped
// on every start). A receiver that sees seq jump knows events were lost
// (ring overflow) or skipped (node events deferred, see lan_log.h) and
// can fetch what is left with GET /events?since=<seq> (lan_api.h).
//
// Send API (lan_api.cpp): one HTTP/1.1 request per connection, at most
// kMaxRequest bytes, bearer token, flat JSON object body.
#pragma once

#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>

namespace lanapi {

constexpr size_t kMaxText = 160;      // MeshCore MAX_TEXT_LEN
constexpr size_t kMaxChanName = 31;   // companion channel name field
constexpr size_t kMaxIdentName = 16;  // MAX_NODE_NAME
constexpr size_t kMaxIdents = 4;
constexpr size_t kMaxRequest = 2048;  // request line + headers + body

// ---------------------------------------------------------------------------
// Text

// Copies `n` bytes as valid UTF-8 into out (cap includes the NUL). Invalid
// or overlong sequences, surrogates and C0/DEL control bytes become '?'
// (tab and newline become a space). A sequence that would not fit whole
// is dropped, so the output never ends in a partial character. Returns
// the output length.
size_t sanitizeUtf8(const uint8_t* in, size_t n, char* out, size_t cap);

// Largest prefix of s (length len) of at most maxBytes that does not cut
// a UTF-8 sequence. s must already be valid UTF-8.
size_t utf8Prefix(const char* s, size_t len, size_t maxBytes);

// Appends s as a JSON string literal (quotes included).
void jsonString(std::string& out, const char* s);

// ---------------------------------------------------------------------------
// Events and the ring

enum class EventType : uint8_t { kChannel = 1, kDm = 2, kNode = 3, kStats = 4, kTraffic = 5, kAnon = 6, kMbox = 7, kWifi = 8 };

constexpr size_t kMaxPathBytes = 64;  // MAX_PATH_SIZE

// Fields of a heard-node observation (kNode). The node name goes in
// Event::from, the ADVERT timestamp in Event::ts.
struct NodeObs {
    uint8_t pub[32] = {};
    uint8_t role = 0;
    bool sigValid = false;
    bool viaLan = false;       // ADVERT arrived over the LAN link
    bool hasLoc = false;
    float lat = 0, lon = 0;
    uint8_t pathHashSize = 1;
    uint8_t pathLen = 0;       // bytes in path
    uint8_t path[kMaxPathBytes] = {};
};

// Fields of an interval statistics event (kStats); see stats_proto.h.
// No member initialisers, so it can share Event's union with NodeObs.
struct StatsObs {
    uint32_t durS, upS;
    uint32_t rx, tx, relay, lanRx, lanTx, dup, lanSupp, malformed, crc;
    uint32_t rxAirMs, txAirMs;
    uint16_t types[16];
    uint32_t noiseN;
    float noiseMin, noiseAvg, noiseMax;
    uint32_t heap, heapMin;
    // Battery at the end of the interval (battery.h); battMv 0 = no
    // reading. battChg is homebatt::Charge.
    uint16_t battMv;
    uint8_t battPct, battChg;
};

// Fields of a traffic attribution event (kTraffic, traffic_proto.h):
// one part of the per-key counts of one stats interval. Rows are
// (kind << 4 | payload type, hash byte, count). Event::text carries
// "hh=name,..." for channel hashes of channels this node has.
constexpr size_t kTrafficRows = 24;
struct TrafficObs {
    uint32_t durS, upS;
    uint8_t part, parts, n;
    uint16_t overflow;
    uint8_t kind[kTrafficRows];
    uint8_t key[kTrafficRows];
    uint16_t count[kTrafficRows];
};

// Fields of an anonymous-request event (kAnon, traffic_proto.h
// AnonTable): ANON_REQ counts per (sender key prefix, dest hash) for one
// stats interval, at most kAnonRows per part.
constexpr size_t kAnonRows = 8;
struct AnonObs {
    uint32_t durS, upS;
    uint8_t part, parts, n;
    uint16_t overflow;
    uint8_t pub[kAnonRows][8];
    uint8_t dest[kAnonRows];
    uint16_t count[kAnonRows];
};

// Fields of a mailbox event (kMbox): a DM for the owner was stored while
// they are away. Only the number of held entries, never sender or text:
//
//   {"type":"mbox","n":3,"ts":1700000000,...}
struct MboxObs {
    uint32_t n;
};

// Fields of a planned WiFi-off event (kWifi, power.h `power wifi`): the
// node is about to switch WiFi off on purpose, or has it back. max_s is
// the longest the off period can still last (rest of the night window),
// 0 = no end known. The receiver can then tell silence from a fault:
//
//   {"type":"wifi","state":"off","reason":"night","max_s":21600,...}
struct WifiObs {
    uint8_t off;        // 1 = going off, 0 = back on
    uint8_t reason;     // homewifi::Mode of the policy that decided
    uint32_t maxS;
};

struct Event {
    EventType type = EventType::kChannel;
    char channel[kMaxChanName + 1] = {};  // channel name (kChannel)
    char to[kMaxIdentName + 1] = {};      // receiving identity (kDm)
    char from[33] = {};                   // sender name
    char fromKey[13] = {};                // sender pubkey prefix, hex (kDm)
    char text[kMaxText + 1] = {};
    uint32_t ts = 0;                      // sender timestamp
    int16_t rssi = 0;
    float snr = 0;
    uint8_t hops = 0;
    uint32_t id = 0;                      // mailbox id
    uint32_t seq = 0;                     // set by EventRing::push
    // Route type and region scope of the packet (scope_tag.h). route
    // 0xFF (unset) leaves all three out of the JSON.
    uint8_t route = 0xFF;
    uint16_t tcode = 0;                   // transport_codes[0], 0 when absent
    char scope[31] = {};                  // region name, "none" or "unknown"
    // kStats: RF floods first heard in the interval, by scope: unscoped,
    // known region (forwarding table or watch list), unknown code.
    uint16_t floods[3] = {};
    // kNode uses obs, kStats uses stats. A union, so the stats fields
    // cost no ring RAM.
    union {
        NodeObs obs{};
        StatsObs stats;
        TrafficObs traffic;
        AnonObs anon;
        MboxObs mbox;
        WifiObs wifi;
    };
};
static_assert(sizeof(StatsObs) <= sizeof(NodeObs), "StatsObs must not grow Event");
static_assert(sizeof(TrafficObs) <= sizeof(NodeObs), "TrafficObs must not grow Event");
static_assert(sizeof(AnonObs) <= sizeof(NodeObs), "AnonObs must not grow Event");

// One JSON object (no trailing comma). node = this node's name. A
// non-zero boot adds "seq" and "boot".
void encodeEvent(const Event& e, const char* node, std::string& out, uint32_t boot = 0);

// Fixed ring of the most recent events. The newest pending() entries are
// waiting to be POSTed; older ones were delivered and are kept so
// GET /events?since= can serve them again. When full, push drops the
// oldest entry, delivered first; dropped() counts pending events lost
// that way.
template <size_t N>
class EventRing {
public:
    // Adds an event; returns true when a pending event was dropped.
    bool push(const Event& e) {
        bool dropped = false;
        if (_count == N) {
            if (_pending == _count) {
                _pending--;
                _dropped++;
                dropped = true;
            }
            _head = (_head + 1) % N;
            _count--;
        }
        Event& slot = _items[(_head + _count) % N];
        slot = e;
        slot.seq = ++_nextSeq;
        _count++;
        _pending++;
        return dropped;
    }
    // Every retained event, delivered or not.
    size_t size() const { return _count; }
    const Event& at(size_t i) const { return _items[(_head + i) % N]; }
    // Events not yet delivered, oldest first.
    size_t pending() const { return _pending; }
    const Event& pendingAt(size_t i) const { return at(_count - _pending + i); }
    // Marks every pending event with seq <= lastSeq as delivered.
    void markSent(uint32_t lastSeq) {
        while (_pending > 0 && (int32_t)(pendingAt(0).seq - lastSeq) <= 0) _pending--;
    }
    // Index of the first retained event with seq > since (size() if none).
    size_t indexAfter(uint32_t since) const {
        size_t i = 0;
        while (i < _count && (int32_t)(at(i).seq - since) <= 0) i++;
        return i;
    }
    // Seq of the newest event produced this boot (0 = none yet).
    uint32_t lastSeq() const { return _nextSeq; }
    // Seq of the oldest retained event (lastSeq() + 1 when empty).
    uint32_t firstSeq() const { return _count ? at(0).seq : _nextSeq + 1; }
    // Consumes a seq number without storing an event, for an event that
    // was produced but not queued (a deferred node event), so the
    // receiver still sees the gap.
    void skip() { ++_nextSeq; }
    void clear() { _head = _count = _pending = 0; }
    uint32_t dropped() const { return _dropped; }

private:
    Event _items[N];
    size_t _head = 0, _count = 0, _pending = 0;
    uint32_t _nextSeq = 0;
    uint32_t _dropped = 0;
};

// JSON array of the oldest pending events, at most maxEvents and maxBytes
// (at least one event is always included). Returns the count; lastSeq gets
// the seq of the last event encoded.
template <size_t N>
size_t encodeBatch(const EventRing<N>& ring, const char* node, size_t maxEvents, size_t maxBytes,
                   std::string& out, uint32_t& lastSeq, uint32_t boot = 0) {
    out = "[";
    size_t n = 0;
    std::string one;
    for (size_t i = 0; i < ring.pending() && n < maxEvents; i++) {
        one.clear();
        encodeEvent(ring.pendingAt(i), node, one, boot);
        if (n > 0 && out.size() + 1 + one.size() + 1 > maxBytes) break;
        if (n > 0) out += ',';
        out += one;
        lastSeq = ring.pendingAt(i).seq;
        n++;
    }
    out += ']';
    return n;
}

// GET /events?since=<seq> body: retained events with seq > since, at most
// maxEvents / maxBytes (at least one when any is left).
//   {"node":"home-a","boot":7,"first_seq":12,"last_seq":40,"pending":3,
//    "more":false,"events":[...]}
// first_seq is the oldest seq still retained: when since + 1 < first_seq
// the events in between are gone. more says another page is waiting
// (ask again with since = seq of the last event returned).
template <size_t N>
size_t encodeSince(const EventRing<N>& ring, const char* node, uint32_t boot, uint32_t since,
                   size_t maxEvents, size_t maxBytes, std::string& out) {
    char head[160];
    snprintf(head, sizeof(head), ",\"boot\":%lu,\"first_seq\":%lu,\"last_seq\":%lu,\"pending\":%u",
             (unsigned long)boot, (unsigned long)ring.firstSeq(), (unsigned long)ring.lastSeq(),
             (unsigned)ring.pending());
    out = "{\"node\":";
    jsonString(out, node ? node : "");
    out += head;
    std::string evs = "[";
    size_t i = ring.indexAfter(since), n = 0;
    std::string one;
    for (; i < ring.size() && n < maxEvents; i++) {
        one.clear();
        encodeEvent(ring.at(i), node, one, boot);
        if (n > 0 && evs.size() + 1 + one.size() + 1 > maxBytes) break;
        if (n > 0) evs += ',';
        evs += one;
        n++;
    }
    evs += ']';
    out += i < ring.size() ? ",\"more\":true,\"events\":" : ",\"more\":false,\"events\":";
    out += evs;
    out += '}';
    return n;
}

// Per-node rate limit for heard-node events: one event per node per
// interval, except that the first sighting and a change of name, role or
// location (`sig`, a hash of those) always pass. Remembers the N most
// recently posted nodes by the first 8 bytes of their key; the oldest
// entry is reused when full, which at worst lets an extra event through.
template <size_t N>
class NodeRate {
public:
    bool allow(const uint8_t key[8], uint32_t sig, uint32_t nowMs, uint32_t intervalMs) {
        size_t slot = N, oldest = 0;
        for (size_t i = 0; i < _used; i++) {
            if (memcmp(_e[i].key, key, 8) == 0) { slot = i; break; }
            if ((int32_t)(_e[i].at - _e[oldest].at) < 0) oldest = i;
        }
        if (slot == N) {
            slot = _used < N ? _used++ : oldest;
            memcpy(_e[slot].key, key, 8);
        } else if (_e[slot].sig == sig && nowMs - _e[slot].at < intervalMs) {
            return false;
        }
        _e[slot].sig = sig;
        _e[slot].at = nowMs;
        return true;
    }
    void clear() { _used = 0; }

private:
    struct Entry {
        uint8_t key[8];
        uint32_t sig;
        uint32_t at;
    };
    Entry _e[N] = {};
    size_t _used = 0;
};

// Hash of the fields whose change makes NodeRate post at once.
uint32_t nodeSig(const char* name, uint8_t role, bool hasLoc, float lat, float lon);

// One entry of the GET /nodes snapshot (the node table, lan_api.h).
struct NodeSnap {
    uint8_t pub[32] = {};
    bool hasKey = false;
    uint8_t hash = 0;          // path hash, used when there is no key
    char name[33] = {};
    uint8_t role = 0;
    uint32_t advTs = 0;
    uint32_t ageS = 0;         // seconds since last heard
    int16_t rssi = 0;
    float snr = 0;
    uint8_t hops = 0;
    bool sigValid = false;
    bool hasLoc = false;
    float lat = 0, lon = 0;
};
void encodeNodeSnap(const NodeSnap& n, std::string& out);

// Value of `key` in the query string of a request path ("/x?a=1&b=2"),
// as an unsigned decimal. False when absent or not a number.
bool queryUint(const std::string& path, const char* key, uint32_t& out);
// Path without the query string.
std::string pathOnly(const std::string& path);

// Retry delay after `failures` consecutive failed POSTs: 5 s doubling,
// capped at 5 minutes.
uint32_t backoffMs(uint32_t failures);

// ---------------------------------------------------------------------------
// Targets and clients

struct Url {
    bool https = false;
    std::string host;
    uint16_t port = 0;
    std::string path;
};

// http(s)://host[:port][/path]. No userinfo, query kept in path.
bool parseUrl(const char* s, Url& out);

// Dotted IPv4 literal.
bool parseIpv4(const char* s, uint8_t out[4]);

// RFC 1918 and link-local IPv4, the companion server's rule.
inline bool isPrivateIpv4(const uint8_t ip[4]) {
    uint8_t a = ip[0], b = ip[1];
    return a == 10 || (a == 172 && (b & 0xF0) == 16) || (a == 192 && b == 168) ||
           (a == 169 && b == 254);
}

// Token bucket: `burst` tokens, one more every refillMs.
class TokenBucket {
public:
    TokenBucket(uint32_t burst, uint32_t refillMs) : _burst(burst), _refill(refillMs), _tokens(burst) {}
    bool take(uint32_t nowMs) {
        if (!_started) { _started = true; _last = nowMs; }
        uint32_t elapsed = nowMs - _last;
        if (elapsed >= _refill) {
            uint32_t add = elapsed / _refill;
            _tokens = (_tokens + add >= _burst) ? _burst : _tokens + add;
            _last += add * _refill;
            if (_tokens == _burst) _last = nowMs;
        }
        if (_tokens == 0) return false;
        _tokens--;
        return true;
    }
    void reset() { _tokens = _burst; _started = false; }

private:
    uint32_t _burst, _refill, _tokens;
    uint32_t _last = 0;
    bool _started = false;
};

// True when header is "Bearer <token>" and token is non-empty. Constant
// time in the token length.
bool bearerMatches(const char* header, const std::string& token);

// Comma-separated name list (spaces around names ignored). "*" matches
// every name except the public channel.
bool listHas(const std::string& csv, const char* name);

// Channel allow-list rule shared by logging and sending: the public
// channel only when allowPublic and it is named in the list explicitly.
bool channelAllowed(const std::string& csv, const char* name, bool isPublic, bool allowPublic);

// ---------------------------------------------------------------------------
// HTTP requests

enum class Parse { kIncomplete, kOk, kBad, kTooLarge };

struct Request {
    std::string method;
    std::string path;
    std::string auth;  // Authorization header value
    std::string body;
};

// Parses one request from buf. kIncomplete until the headers and
// Content-Length bytes of body are there.
Parse parseRequest(const char* buf, size_t len, Request& out);

// POST /send body: {"identity": "...", "to": "<hex prefix>" | "channel":
// "...", "text": "..."}. Only flat string members; unknown keys are
// ignored, anything else (nesting, numbers, duplicates of known keys) is
// refused. Text is returned as given (sanitise separately).
struct SendRequest {
    std::string identity;
    std::string to;
    std::string channel;
    std::string text;
};
bool parseSendJson(const std::string& body, SendRequest& out, std::string& err);

// ---------------------------------------------------------------------------
// Extra identities

// Name rule: 1..16 of [A-Za-z0-9_.-].
bool validIdentName(const char* s);

// Hex string of 2..64 even digits into out (len/2 bytes). Returns bytes.
size_t parseHex(const char* s, uint8_t* out, size_t cap);

// Indices of identities whose path hash (pubkey[0]) is `hash`, starting
// after `after` (-1 = first). Returns -1 when none is left. Several
// identities may share a hash; the caller tries each until one decrypts.
int nextIdentForHash(const uint8_t (*pubs)[32], size_t n, uint8_t hash, int after);

// Per-identity replay guard: remembers the last 16 (src hash, ack) pairs
// so a repeated DM is ACKed again but logged once.
class ReplayRing {
public:
    // Returns true when (src, ack) was already seen; records it otherwise.
    bool seen(uint8_t src, uint32_t ack) {
        for (size_t i = 0; i < kN; i++) {
            if (_used[i] && _src[i] == src && _ack[i] == ack) return true;
        }
        _src[_next] = src;
        _ack[_next] = ack;
        _used[_next] = true;
        _next = (_next + 1) % kN;
        return false;
    }
    void clear() {
        for (size_t i = 0; i < kN; i++) _used[i] = false;
        _next = 0;
    }

private:
    static constexpr size_t kN = 16;
    uint8_t _src[kN] = {};
    uint32_t _ack[kN] = {};
    bool _used[kN] = {};
    size_t _next = 0;
};

}  // namespace lanapi
