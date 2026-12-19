// Duplicate suppression and delayed-transmit bookkeeping for repeater mode
// (home-node build, issue #185). Header-only and free of Arduino
// dependencies so tools/tests/home_link/ can compile it on the host.
//
// A packet is identified by an 8-byte key: the first bytes of
// SHA-256(payload type || payload), the identity upstream MeshCore uses for
// its seen-table. The path is not part of the key, so the same packet heard
// over different routes, or over RF and the LAN link, collapses to one key.
#pragma once

#include <cstddef>
#include <cstdint>
#include <cstring>

namespace relay {

constexpr size_t kKeyLen = 8;

// Ring buffer of recently seen packet keys. Oldest entries are overwritten.
template <size_t N>
class SeenTable {
public:
    bool contains(const uint8_t* key) const {
        for (size_t i = 0; i < N; i++) {
            if (_used[i] && memcmp(_keys[i], key, kKeyLen) == 0) return true;
        }
        return false;
    }

    // Returns true when `key` was already present; records it otherwise.
    bool checkAndMark(const uint8_t* key) {
        if (contains(key)) return true;
        memcpy(_keys[_next], key, kKeyLen);
        _used[_next] = true;
        _next = (_next + 1) % N;
        return false;
    }

private:
    uint8_t _keys[N][kKeyLen] = {};
    bool _used[N] = {};
    size_t _next = 0;
};

// Packets that arrived over the LAN link and wait out a random delay before
// being transmitted over RF. If the same packet is heard over RF during the
// delay (a peer's repeat, or another repeater), cancel() drops it, so two
// bridged nodes that both cover an area spend about one repeat of airtime.
template <size_t N, size_t MaxLen>
class DelayedTxQueue {
public:
    // Entries still queued this long after push() are discarded instead of
    // transmitted: a stale repeat is worse than none.
    static constexpr uint32_t kMaxAgeMs = 5000;

    // Returns false when full or `len` is out of range.
    bool push(const uint8_t* key, const uint8_t* data, size_t len,
              uint32_t now, uint32_t delayMs) {
        if (len == 0 || len > MaxLen) return false;
        for (auto& e : _entries) {
            if (e.used) continue;
            e.used = true;
            memcpy(e.key, key, kKeyLen);
            memcpy(e.data, data, len);
            e.len = len;
            e.queuedAt = now;
            e.due = now + delayMs;
            return true;
        }
        return false;
    }

    // Drops queued entries with this key. Returns how many were dropped.
    size_t cancel(const uint8_t* key) {
        size_t n = 0;
        for (auto& e : _entries) {
            if (e.used && memcmp(e.key, key, kKeyLen) == 0) {
                e.used = false;
                n++;
            }
        }
        _cancelled += n;
        return n;
    }

    // Copies one entry whose delay has elapsed into `out` and removes it.
    // Expired entries are discarded on the way. Comparisons are
    // millis()-wrap safe.
    bool popDue(uint32_t now, uint8_t* out, size_t& len) {
        for (auto& e : _entries) {
            if (!e.used) continue;
            if ((int32_t)(now - e.queuedAt) > (int32_t)kMaxAgeMs) {
                e.used = false;
                _expired++;
                continue;
            }
            if ((int32_t)(now - e.due) >= 0) {
                memcpy(out, e.data, e.len);
                len = e.len;
                e.used = false;
                return true;
            }
        }
        return false;
    }

    size_t size() const {
        size_t n = 0;
        for (const auto& e : _entries) n += e.used ? 1 : 0;
        return n;
    }

    uint32_t cancelledCount() const { return _cancelled; }
    uint32_t expiredCount() const { return _expired; }

private:
    struct Entry {
        bool used = false;
        uint8_t key[kKeyLen] = {};
        uint8_t data[MaxLen] = {};
        size_t len = 0;
        uint32_t queuedAt = 0;
        uint32_t due = 0;
    };
    Entry _entries[N];
    uint32_t _cancelled = 0;
    uint32_t _expired = 0;
};

}  // namespace relay
