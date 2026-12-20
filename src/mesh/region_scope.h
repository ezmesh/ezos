// MeshCore region scopes ("transport codes"), ported from upstream
// ripplebiz/MeshCore (pin in upstream.h):
//   src/helpers/TransportKeyStore.cpp  TransportKey::calcTransportCode,
//                                      TransportKeyStore::getAutoKeyFor
//   src/helpers/RegionMap.cpp          getTransportKeysFor, findMatch
//   examples/simple_repeater/MyMesh.cpp onRecvPacket, allowPacketForward,
//                                      sendFloodScoped
//
// A region is a public name such as "nl" or "nl-zh". Its 16-byte key is
// the first 16 bytes of SHA-256("#" + name) (a leading '#' in the name
// is not doubled). A flood sent "in" a region goes out as
// TRANSPORT_FLOOD with transport_codes[0] = the first two bytes of
// HMAC-SHA256(key, payload_type || payload), read little-endian, with
// the reserved values 0x0000 and 0xFFFF nudged to 0x0001 / 0xFFFE;
// transport_codes[1] is 0. Code 0 means "unscoped".
//
// Repeaters keep a table of regions, each allowing or denying flood
// forwarding, plus a wildcard entry for unscoped FLOOD packets. A
// scoped flood is forwarded only when its code matches a region that
// allows flooding; an unscoped flood only when the wildcard allows it.
// Upstream "$name" private regions (keys from a keystore) are not
// supported: their key store is unimplemented upstream too.
//
// Header-only and free of Arduino headers so tools/tests/region_scope/
// can build it on the host; SHA-256 and HMAC are injected.
#pragma once

#include <cstddef>
#include <cstdint>
#include <cstring>

namespace scope {

using Sha256Fn = bool (*)(const uint8_t* data, size_t len, uint8_t out[32]);
using HmacFn = bool (*)(const uint8_t* key, size_t keyLen, const uint8_t* data, size_t len,
                        uint8_t out[32]);

constexpr size_t kKeyLen = 16;
constexpr size_t kMaxName = 30;  // upstream RegionEntry::name is char[31]

struct Key {
    uint8_t bytes[kKeyLen] = {};
};

// Upstream RegionMap::is_name_char: alphanumerics, '-', '#', '$' and any
// byte >= 'A' (which admits accented UTF-8). We only accept ASCII here,
// since names are typed on the T-Deck and shown with bitmap fonts, and
// reject '$' (private regions are unsupported). A single leading '#' is
// allowed and ignored.
inline bool validName(const char* name) {
    if (!name) return false;
    if (*name == '#') name++;
    size_t n = strlen(name);
    if (n == 0 || n > kMaxName - 1) return false;
    for (size_t i = 0; i < n; i++) {
        char c = name[i];
        bool ok = c == '-' || c == '_' || (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') ||
                  (c >= 'A' && c <= 'Z');
        if (!ok) return false;
    }
    return true;
}

// Key for a public ("hashtag") region: SHA-256("#" + name)[0..16].
inline bool deriveKey(Sha256Fn sha, const char* name, Key& out) {
    if (!validName(name)) return false;
    if (*name == '#') name++;
    char buf[kMaxName + 2];
    buf[0] = '#';
    size_t n = strlen(name);
    memcpy(buf + 1, name, n);
    uint8_t digest[32];
    if (!sha(reinterpret_cast<const uint8_t*>(buf), n + 1, digest)) return false;
    memcpy(out.bytes, digest, kKeyLen);
    return true;
}

// transport_codes[0] for a packet sent in the region with `key`.
// Returns 0 (unscoped) only if the HMAC fails.
inline uint16_t transportCode(HmacFn hmac, const Key& key, uint8_t payloadType,
                              const uint8_t* payload, size_t payloadLen) {
    uint8_t buf[1 + 255];
    if (payloadLen > sizeof(buf) - 1) return 0;
    buf[0] = payloadType;
    memcpy(buf + 1, payload, payloadLen);
    uint8_t mac[32];
    if (!hmac(key.bytes, kKeyLen, buf, 1 + payloadLen, mac)) return 0;
    uint16_t code = (uint16_t)(mac[0] | (mac[1] << 8));
    if (code == 0) code = 1;
    else if (code == 0xFFFF) code = 0xFFFE;
    return code;
}

// Forwarding table of a repeater. `N` regions plus the wildcard.
template <size_t N>
class RegionTable {
public:
    struct Entry {
        char name[kMaxName + 1];
        Key key;
        bool allowFlood;
    };

    size_t count() const { return _count; }
    const Entry& at(size_t i) const { return _entries[i]; }
    bool wildcardAllowsFlood() const { return _wildcardFlood; }
    void setWildcardFlood(bool allow) { _wildcardFlood = allow; }

    int find(const char* name) const {
        if (!name) return -1;
        if (*name == '#') name++;
        for (size_t i = 0; i < _count; i++) {
            if (strcmp(_entries[i].name, name) == 0) return (int)i;
        }
        return -1;
    }

    // Adds `name` (or updates its flag). Upstream `region put` enables
    // flooding for new entries. Returns false on a bad name or a full table.
    bool put(Sha256Fn sha, const char* name, bool allowFlood = true) {
        int i = find(name);
        if (i >= 0) {
            _entries[i].allowFlood = allowFlood;
            return true;
        }
        if (_count >= N) return false;
        Entry& e = _entries[_count];
        if (!deriveKey(sha, name, e.key)) return false;
        if (*name == '#') name++;
        strncpy(e.name, name, kMaxName);
        e.name[kMaxName] = 0;
        e.allowFlood = allowFlood;
        _count++;
        return true;
    }

    bool remove(const char* name) {
        int i = find(name);
        if (i < 0) return false;
        for (size_t j = (size_t)i; j + 1 < _count; j++) _entries[j] = _entries[j + 1];
        _count--;
        return true;
    }

    bool setFlood(const char* name, bool allow) {
        int i = find(name);
        if (i < 0) return false;
        _entries[i].allowFlood = allow;
        return true;
    }

    void clear() { _count = 0; }

    // Upstream allowPacketForward for flood routes: TRANSPORT_FLOOD
    // (route 0) with code 0 is treated as unscoped; FLOOD (route 1)
    // follows the wildcard; anything else is not a flood.
    bool floodAllowed(HmacFn hmac, uint8_t routeType, uint16_t code0, uint8_t payloadType,
                      const uint8_t* payload, size_t payloadLen) const {
        if (routeType == 0x01 || (routeType == 0x00 && code0 == 0)) return _wildcardFlood;
        if (routeType != 0x00) return false;
        for (size_t i = 0; i < _count; i++) {
            if (!_entries[i].allowFlood) continue;
            if (transportCode(hmac, _entries[i].key, payloadType, payload, payloadLen) == code0) {
                return true;
            }
        }
        return false;
    }

private:
    Entry _entries[N] = {};
    size_t _count = 0;
    bool _wildcardFlood = true;
};

}  // namespace scope
