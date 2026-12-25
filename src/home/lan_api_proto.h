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
// Send API (lan_api.cpp): one HTTP/1.1 request per connection, at most
// kMaxRequest bytes, bearer token, flat JSON object body.
#pragma once

#include <cstddef>
#include <cstdint>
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

enum class EventType : uint8_t { kChannel = 1, kDm = 2 };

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
};

// One JSON object (no trailing comma). node = this node's name.
void encodeEvent(const Event& e, const char* node, std::string& out);

template <size_t N>
class EventRing {
public:
    // Adds an event; returns true when the oldest one was dropped.
    bool push(const Event& e) {
        bool dropped = false;
        if (_count == N) {
            _head = (_head + 1) % N;
            _count--;
            _dropped++;
            dropped = true;
        }
        Event& slot = _items[(_head + _count) % N];
        slot = e;
        slot.seq = ++_nextSeq;
        _count++;
        return dropped;
    }
    size_t size() const { return _count; }
    const Event& at(size_t i) const { return _items[(_head + i) % N]; }
    // Removes every event with seq <= lastSeq (they were delivered).
    void popThrough(uint32_t lastSeq) {
        while (_count > 0 && (int32_t)(_items[_head].seq - lastSeq) <= 0) {
            _head = (_head + 1) % N;
            _count--;
        }
    }
    void clear() { _head = _count = 0; }
    uint32_t dropped() const { return _dropped; }

private:
    Event _items[N];
    size_t _head = 0, _count = 0;
    uint32_t _nextSeq = 0;
    uint32_t _dropped = 0;
};

// JSON array of the oldest events, at most maxEvents and maxBytes (at
// least one event is always included). Returns the count; lastSeq gets
// the seq of the last event encoded.
template <size_t N>
size_t encodeBatch(const EventRing<N>& ring, const char* node, size_t maxEvents, size_t maxBytes,
                   std::string& out, uint32_t& lastSeq) {
    out = "[";
    size_t n = 0;
    std::string one;
    for (size_t i = 0; i < ring.size() && n < maxEvents; i++) {
        one.clear();
        encodeEvent(ring.at(i), node, one);
        if (n > 0 && out.size() + 1 + one.size() + 1 > maxBytes) break;
        if (n > 0) out += ',';
        out += one;
        lastSeq = ring.at(i).seq;
        n++;
    }
    out += ']';
    return n;
}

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
