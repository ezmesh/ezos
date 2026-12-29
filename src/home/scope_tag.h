// Region-scope tagging of logged packets on the home node (`log`,
// lan_log.h). Pure logic on top of region_scope.h, no Arduino headers, so
// tools/tests/scope_tag/ runs it on the host.
//
// A TRANSPORT_FLOOD / TRANSPORT_DIRECT packet carries transport_codes[0],
// an HMAC over the payload keyed by its region. The code cannot be
// reversed, so a packet is tagged by trying the regions this node knows:
// its forwarding table (MeshCore::regions()) and a separate watch list of
// region names the user only wants to recognise (`region watch <name>`).
// The watch list is its own RegionTable that MeshCore never sees, so
// watching a region does not change forwarding.
//
// Tags: the matching region name; "none" for FLOOD / DIRECT and for a
// transport route with code 0 (unscoped); "unknown" for a non-zero code
// that matches no known region.
#pragma once

#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstring>

#include "../mesh/region_scope.h"

namespace scopetag {

constexpr uint8_t kRouteUnset = 0xFF;
constexpr size_t kTagLen = scope::kMaxName + 1;

enum class Kind : uint8_t { kNone = 0, kKnown = 1, kUnknown = 2 };

// MeshCore route type (header bits 0-1) as logged.
inline const char* routeName(uint8_t route) {
    switch (route) {
        case 0: return "transport_flood";
        case 1: return "flood";
        case 2: return "direct";
        case 3: return "transport_direct";
        default: return "";
    }
}

inline bool isTransport(uint8_t route) { return route == 0 || route == 3; }
inline bool isFlood(uint8_t route) { return route == 0 || route == 1; }

template <size_t N>
bool findIn(scope::HmacFn hmac, const scope::RegionTable<N>& t, uint16_t code, uint8_t payloadType,
            const uint8_t* payload, size_t len, char* out, size_t cap) {
    for (size_t i = 0; i < t.count(); i++) {
        if (scope::transportCode(hmac, t.at(i).key, payloadType, payload, len) == code) {
            snprintf(out, cap, "%s", t.at(i).name);
            return true;
        }
    }
    return false;
}

// Tags a packet. `out` (kTagLen bytes) gets the region name, "none" or
// "unknown". The forwarding table is tried before the watch list.
template <size_t N, size_t M>
Kind classify(scope::HmacFn hmac, const scope::RegionTable<N>& own, const scope::RegionTable<M>& watch,
              uint8_t route, uint16_t code, uint8_t payloadType, const uint8_t* payload, size_t len,
              char* out) {
    if (!isTransport(route) || code == 0) {
        snprintf(out, kTagLen, "none");
        return Kind::kNone;
    }
    if (findIn(hmac, own, code, payloadType, payload, len, out, kTagLen) ||
        findIn(hmac, watch, code, payloadType, payload, len, out, kTagLen)) {
        return Kind::kKnown;
    }
    snprintf(out, kTagLen, "unknown");
    return Kind::kUnknown;
}

// Watch list persistence: comma-separated names. Invalid names and
// entries past the table size are skipped. Returns the count loaded.
template <size_t M>
size_t loadWatch(scope::Sha256Fn sha, scope::RegionTable<M>& t, const char* csv) {
    t.clear();
    char name[scope::kMaxName + 2];
    const char* p = csv ? csv : "";
    while (*p) {
        const char* end = strchr(p, ',');
        size_t len = end ? (size_t)(end - p) : strlen(p);
        if (len > 0 && len < sizeof(name)) {
            memcpy(name, p, len);
            name[len] = 0;
            t.put(sha, name, false);
        }
        if (!end) break;
        p = end + 1;
    }
    return t.count();
}

}  // namespace scopetag
