// Per-packet traffic attribution for the home node (`log stats on`).
// Pure logic, no Arduino headers, so tools/tests/home_stats/ runs it on
// the host.
//
// Every packet first heard over RF (MeshCore FirstSeenHook) is counted
// into a small table keyed by (kind, payload type, 1-byte hash). The table
// covers the same 5-minute interval as the stats event (stats_proto.h)
// and is drained into kTraffic events when that interval closes, so the
// hub can draw per-hour sparklines and compute rates over the same
// observed time as the other statistics. One record per packet would
// need a ring slot per packet; per-interval counts keep the push at a
// few events per 5 minutes however busy the mesh is.
//
// Only header fields are used: payload type, route, path hashes, and the
// first payload bytes that MeshCore sends in clear (source hash of
// REQ / RESPONSE / TXT_MSG / PATH, channel hash of GRP_TXT / GRP_DATA,
// first pubkey byte of an ADVERT). Nothing is decrypted here, and RSSI /
// SNR are not kept per key (the stats event has the noise floor).
//
// Kinds (Row::kind high nibble; the low nibble is the payload type):
//   kSrc    source hash of REQ / RESPONSE / TXT_MSG / PATH
//   kChan   channel hash of GRP_TXT / GRP_DATA
//   kEntry  first path hash of a flood with hops > 0: the repeater that
//           relayed it first ("entry repeater")
//   kRelay  every path hash of a flood, any position (type nibble 0)
//   kLast   last path hash of a flood with hops > 0: the repeater we
//           heard it from (type nibble 0)
//   kZero   sender of a 0-hop flood: ADVERT pubkey[0] or the source hash
//   kAdv    ADVERT originator pubkey[0], any hop count
// Direct-routed packets carry the hops still ahead, not the hops behind,
// so they count only for kSrc / kChan / kAdv. With multi-byte path
// hashes, the first byte of each hop hash is used.
#pragma once

#include <cstddef>
#include <cstdint>
#include <cstring>

namespace hometraffic {

enum Kind : uint8_t { kSrc = 1, kChan = 2, kEntry = 3, kRelay = 4, kLast = 5, kZero = 6, kAdv = 7 };

// MeshCore payload / route types used here (src/mesh/packet.h).
constexpr uint8_t kReq = 0, kResponse = 1, kTxtMsg = 2, kAdvert = 4, kGrpTxt = 5, kGrpData = 6, kAnonReq = 7,
                  kPath = 8;
constexpr uint8_t kRouteTransportFlood = 0, kRouteFlood = 1;

struct Row {
    uint8_t kind;  // Kind << 4 | payload type
    uint8_t key;   // hash byte
    uint16_t n;    // saturates at 0xFFFF
};

// Header fields of one packet.
struct Pkt {
    uint8_t type = 0, route = 0;
    uint8_t hops = 0, hashSize = 1;
    const uint8_t* path = nullptr;  // hops * hashSize bytes
    const uint8_t* payload = nullptr;
    size_t payloadLen = 0;
};

template <size_t N>
class Table {
public:
    void note(const Pkt& p) {
        bool flood = p.route == kRouteFlood || p.route == kRouteTransportFlood;
        if ((p.type == kReq || p.type == kResponse || p.type == kTxtMsg || p.type == kPath) && p.payloadLen >= 2) {
            add(kSrc, p.type, p.payload[1]);
            if (flood && p.hops == 0) add(kZero, p.type, p.payload[1]);
        }
        if ((p.type == kGrpTxt || p.type == kGrpData) && p.payloadLen >= 1) add(kChan, p.type, p.payload[0]);
        if (p.type == kAdvert && p.payloadLen >= 32) {
            add(kAdv, p.type, p.payload[0]);
            if (flood && p.hops == 0) add(kZero, p.type, p.payload[0]);
        }
        if (!flood || p.hops == 0 || !p.path || p.hashSize == 0) return;
        add(kEntry, p.type, p.path[0]);
        add(kLast, 0, p.path[(size_t)(p.hops - 1) * p.hashSize]);
        for (uint8_t i = 0; i < p.hops; i++) add(kRelay, 0, p.path[(size_t)i * p.hashSize]);
    }
    size_t size() const { return _n; }
    const Row& at(size_t i) const { return _rows[i]; }
    // Counts lost because the table was full.
    uint32_t overflow() const { return _overflow; }
    void clear() { _n = 0; _overflow = 0; }

private:
    void add(uint8_t kind, uint8_t type, uint8_t key) {
        uint8_t k = (uint8_t)(kind << 4 | (type & 0x0F));
        for (size_t i = 0; i < _n; i++) {
            if (_rows[i].kind == k && _rows[i].key == key) {
                if (_rows[i].n < 0xFFFF) _rows[i].n++;
                return;
            }
        }
        if (_n == N) { _overflow++; return; }
        _rows[_n++] = Row{k, key, 1};
    }
    Row _rows[N] = {};
    size_t _n = 0;
    uint32_t _overflow = 0;
};

// ANON_REQ ([dest_hash:1][sender pubkey:32][MAC:2][ciphertext], the
// login request to a repeater or room server) carries the sender's full
// public key, so it is counted exactly: per (sender key prefix, dest
// hash). 8 key bytes are kept, enough to tell senders apart and to match
// the hub's node list.
struct AnonRow {
    uint8_t pub[8];
    uint8_t dest;
    uint16_t n;  // saturates at 0xFFFF
};

template <size_t N>
class AnonTable {
public:
    void note(const Pkt& p) {
        if (p.type != kAnonReq || p.payloadLen < 33 || !p.payload) return;
        const uint8_t* pub = p.payload + 1;
        uint8_t dest = p.payload[0];
        for (size_t i = 0; i < _n; i++) {
            if (_rows[i].dest == dest && memcmp(_rows[i].pub, pub, 8) == 0) {
                if (_rows[i].n < 0xFFFF) _rows[i].n++;
                return;
            }
        }
        if (_n == N) { _overflow++; return; }
        AnonRow& r = _rows[_n++];
        memcpy(r.pub, pub, 8);
        r.dest = dest;
        r.n = 1;
    }
    size_t size() const { return _n; }
    const AnonRow& at(size_t i) const { return _rows[i]; }
    uint32_t overflow() const { return _overflow; }
    void clear() { _n = 0; _overflow = 0; }

private:
    AnonRow _rows[N] = {};
    size_t _n = 0;
    uint32_t _overflow = 0;
};

}  // namespace hometraffic
