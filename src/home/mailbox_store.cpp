#include "mailbox_store.h"

#include <algorithm>
#include <cstring>

namespace ezmbox {
namespace {

void putU32(uint8_t* p, uint32_t v) {
    for (int i = 0; i < 4; i++) p[i] = (uint8_t)(v >> (8 * i));
}

uint32_t getU32(const uint8_t* p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

constexpr uint8_t kPayloadTxtMsg = 0x02;
constexpr size_t kGroupOff = 14 + kMaxRaw;  // 269

}  // namespace

bool Store::load() {
    _index.clear();
    _nextSeq = 1;
    uint8_t hdr[14];
    for (size_t s = 0; s < _slots; s++) {
        if (!_b.read(s * kSlotLen, hdr, sizeof(hdr))) {
            // A short or missing file reads as empty slots.
            continue;
        }
        if (hdr[0] != kStateValid || hdr[1] == 0) continue;
        Entry e;
        e.seq = getU32(hdr + 2);
        e.id = getU32(hdr + 6);
        e.storedAt = getU32(hdr + 10);
        e.slot = (uint16_t)s;
        e.group = 0;
        if (!_b.read(s * kSlotLen + kGroupOff, &e.group, 1)) e.group = 0;
        if (has(e.id)) {
            freeSlot(e.slot);
            continue;
        }
        _index.push_back(e);
        if (e.seq >= _nextSeq) _nextSeq = e.seq + 1;
    }
    std::sort(_index.begin(), _index.end(),
              [](const Entry& a, const Entry& b) { return a.seq < b.seq; });
    return true;
}

bool Store::has(uint32_t id) const {
    for (const auto& e : _index) {
        if (e.id == id) return true;
    }
    return false;
}

bool Store::freeSlot(uint16_t slot) {
    uint8_t z = 0;
    return _b.write(slot * kSlotLen, &z, 1);
}

bool Store::put(uint32_t id, uint32_t storedAt, const uint8_t* raw, size_t len, uint8_t group) {
    if (len == 0 || len > kMaxRaw || _slots == 0 || has(id)) return false;
    uint16_t slot = 0;
    bool found = false;
    // A group at its quota recycles its own oldest entry (_index is
    // oldest first).
    if (_groupQuota > 0) {
        size_t inGroup = 0;
        for (const auto& e : _index) inGroup += e.group == group;
        if (inGroup >= _groupQuota) {
            for (auto it = _index.begin(); it != _index.end(); ++it) {
                if (it->group != group) continue;
                slot = it->slot;
                _index.erase(it);
                found = true;
                break;
            }
        }
    }
    // Otherwise pick a free slot, else overwrite the oldest entry.
    if (!found && _index.size() < _slots) {
        std::vector<bool> used(_slots, false);
        for (const auto& e : _index) used[e.slot] = true;
        for (size_t s = 0; s < _slots; s++) {
            if (!used[s]) {
                slot = (uint16_t)s;
                found = true;
                break;
            }
        }
    }
    if (!found) {
        slot = _index.front().slot;
        _index.erase(_index.begin());
    }
    uint8_t buf[kSlotLen] = {};
    buf[0] = kStateValid;
    buf[1] = (uint8_t)len;
    uint32_t seq = _nextSeq++;
    putU32(buf + 2, seq);
    putU32(buf + 6, id);
    putU32(buf + 10, storedAt);
    memcpy(buf + 14, raw, len);
    buf[kGroupOff] = group;
    // Write the body first and the state byte last, so a power cut
    // mid-write leaves a free slot rather than a valid-looking torn one.
    buf[0] = 0;
    if (!_b.write(slot * kSlotLen, buf, kSlotLen)) return false;
    uint8_t v = kStateValid;
    if (!_b.write(slot * kSlotLen, &v, 1)) return false;
    if (!_b.sync()) return false;
    _index.push_back({id, seq, storedAt, slot, group});
    return true;
}

bool Store::remove(uint32_t id) {
    for (auto it = _index.begin(); it != _index.end(); ++it) {
        if (it->id != id) continue;
        bool ok = freeSlot(it->slot) && _b.sync();
        _index.erase(it);
        return ok;
    }
    return false;
}

size_t Store::read(uint32_t id, uint8_t* raw, size_t cap, uint32_t* storedAt) {
    for (const auto& e : _index) {
        if (e.id != id) continue;
        uint8_t buf[14 + kMaxRaw];
        if (!_b.read(e.slot * kSlotLen, buf, sizeof(buf))) return 0;
        size_t len = buf[1];
        if (buf[0] != kStateValid || len == 0 || len > cap) return 0;
        memcpy(raw, buf + 14, len);
        if (storedAt) *storedAt = e.storedAt;
        return len;
    }
    return 0;
}

size_t Store::expire(uint32_t nowUnix, uint32_t maxAgeSec) {
    if (nowUnix == 0) return 0;
    size_t dropped = 0;
    for (size_t i = 0; i < _index.size();) {
        const Entry& e = _index[i];
        if (e.storedAt != 0 && e.storedAt <= nowUnix && nowUnix - e.storedAt > maxAgeSec) {
            freeSlot(e.slot);
            _index.erase(_index.begin() + i);
            dropped++;
        } else {
            i++;
        }
    }
    if (dropped) _b.sync();
    return dropped;
}

void Store::clear() {
    for (const auto& e : _index) freeSlot(e.slot);
    _index.clear();
    _b.sync();
}

std::vector<Entry> Store::list() const { return _index; }

uint32_t entryId(bool (*sha256)(const uint8_t*, size_t, uint8_t[32]), const uint8_t* payload,
                 size_t len) {
    uint8_t h[32] = {};
    sha256(payload, len, h);
    return getU32(h);
}

bool wantsPacket(uint8_t ownerHash, const uint8_t contactBits[32], uint8_t payloadType,
                 const uint8_t* payload, size_t payloadLen) {
    if (payloadType != kPayloadTxtMsg || payloadLen < 4) return false;
    if (payload[0] != ownerHash) return false;
    uint8_t src = payload[1];
    return (contactBits[src >> 3] >> (src & 7)) & 1;
}

}  // namespace ezmbox
