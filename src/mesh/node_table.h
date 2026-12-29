// Rules for folding a received ADVERT into the in-memory node table
// (pure logic, no hardware headers; host-tested by tools/tests/identity).
//
// Nodes are keyed on the full 32-byte public key. The 1-byte path hash is
// only a routing hint: many keys share one, so it must never decide which
// entry an ADVERT updates.
//
// Trust rules:
//   * A signed ADVERT for a known signed key is accepted only when its
//     timestamp is newer than the stored one (upstream MeshCore drops
//     older ones the same way), so a recorded ADVERT cannot roll a
//     node's name, location or advert time back.
//   * An unsigned ADVERT never changes a signed entry, and when the
//     table is full it may only displace another unsigned entry.
//   * A signed ADVERT for a new key displaces the least recently heard
//     unsigned entry first, then the least recently heard signed one.
#pragma once
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <vector>
#include "node_info.h"

namespace nodetable {

struct Advert {
    const uint8_t* publicKey = nullptr;   // 32 bytes, required
    const char* name = nullptr;
    uint8_t role = ROLE_UNKNOWN;
    uint32_t timestamp = 0;
    bool hasLocation = false;
    float latitude = 0, longitude = 0;
    bool sigValid = false;
    // Packet metadata.
    uint32_t nowMs = 0;
    float rssi = 0, snr = 0;
    uint8_t hops = 0;
};

enum class Result : uint8_t { Ignored, Updated, Added };

struct Outcome {
    Result result = Result::Ignored;
    NodeInfo* node = nullptr;   // the entry written, when not Ignored
    bool changed = false;       // a persisted field changed
    bool identityChanged = false;  // name or key changed (save soon)
};

inline NodeInfo* findByKey(std::vector<NodeInfo>& nodes, const uint8_t* key) {
    for (auto& n : nodes) {
        if (n.hasPublicKey && memcmp(n.publicKey, key, ED25519_PUBLIC_KEY_SIZE) == 0) return &n;
    }
    return nullptr;
}

// Least recently heard entry, optionally only among unsigned ones.
// lastSeen is millis() and wraps, so ages are compared, not raw values.
inline NodeInfo* oldest(std::vector<NodeInfo>& nodes, uint32_t nowMs, bool unsignedOnly) {
    NodeInfo* best = nullptr;
    for (auto& n : nodes) {
        if (unsignedOnly && n.sigValid) continue;
        if (!best || (uint32_t)(nowMs - n.lastSeen) > (uint32_t)(nowMs - best->lastSeen)) best = &n;
    }
    return best;
}

inline void setName(NodeInfo& n, const char* name) {
    if (name && name[0]) {
        strncpy(n.name, name, MAX_NODE_NAME);
    } else {
        snprintf(n.name, sizeof(n.name), "%02X", n.pathHash);
    }
    n.name[MAX_NODE_NAME] = '\0';
}

inline Outcome apply(std::vector<NodeInfo>& nodes, const Advert& a, size_t cap) {
    Outcome out;
    if (!a.publicKey || cap == 0) return out;
    NodeInfo* n = findByKey(nodes, a.publicKey);
    if (!n) {
        // An entry restored without a key (older stores) carries no
        // identity; a signed ADVERT with the same path hash claims it.
        for (auto& e : nodes) {
            if (!e.hasPublicKey && e.pathHash == a.publicKey[0] && a.sigValid) { n = &e; break; }
        }
    }

    if (n) {
        if (!a.sigValid && n->sigValid) return out;
        if (a.sigValid && n->sigValid && a.timestamp <= n->advertTimestamp) return out;
        if (a.sigValid) n->sigValid = true;
        if (a.name && a.name[0] && strncmp(n->name, a.name, MAX_NODE_NAME) != 0) {
            setName(*n, a.name);
            out.changed = out.identityChanged = true;
        }
        if (!n->hasPublicKey) {
            memcpy(n->publicKey, a.publicKey, ED25519_PUBLIC_KEY_SIZE);
            n->hasPublicKey = true;
            n->pathHash = a.publicKey[0];
            out.changed = out.identityChanged = true;
        }
        if (a.role != ROLE_UNKNOWN && a.role != n->role) {
            n->role = a.role;
            out.changed = true;
        }
        if (a.timestamp > 0 && a.timestamp != n->advertTimestamp) {
            n->advertTimestamp = a.timestamp;
            out.changed = true;
        }
        if (a.hasLocation &&
            (!n->hasLocation || n->latitude != a.latitude || n->longitude != a.longitude)) {
            n->hasLocation = true;
            n->latitude = a.latitude;
            n->longitude = a.longitude;
            out.changed = true;
        } else if (!a.hasLocation && n->hasLocation && a.sigValid) {
            // A newer signed ADVERT without a position means the node
            // stopped sharing it: drop the stored one instead of keeping
            // (and persisting) the old position.
            n->hasLocation = false;
            n->latitude = 0;
            n->longitude = 0;
            out.changed = true;
        }
        n->lastSeen = a.nowMs;
        n->restoredSeenUnix = 0;
        n->lastRssi = a.rssi;
        n->lastSnr = a.snr;
        n->hopCount = a.hops;
        out.result = Result::Updated;
        out.node = n;
        return out;
    }

    NodeInfo fresh{};
    fresh.pathHash = a.publicKey[0];
    setName(fresh, a.name);
    memcpy(fresh.publicKey, a.publicKey, ED25519_PUBLIC_KEY_SIZE);
    fresh.hasPublicKey = true;
    fresh.lastSeen = a.nowMs;
    fresh.advertTimestamp = a.timestamp;
    fresh.lastRssi = a.rssi;
    fresh.lastSnr = a.snr;
    fresh.hopCount = a.hops;
    fresh.role = a.role;
    fresh.hasLocation = a.hasLocation;
    fresh.latitude = a.latitude;
    fresh.longitude = a.longitude;
    fresh.sigValid = a.sigValid;

    if (nodes.size() >= cap) {
        NodeInfo* victim = oldest(nodes, a.nowMs, true);
        if (!victim && a.sigValid) victim = oldest(nodes, a.nowMs, false);
        if (!victim) return out;
        *victim = fresh;   // whole record, including key validity and location
        out.node = victim;
    } else {
        nodes.push_back(fresh);
        out.node = &nodes.back();
    }
    out.result = Result::Added;
    out.changed = true;
    out.identityChanged = true;
    return out;
}

}  // namespace nodetable
