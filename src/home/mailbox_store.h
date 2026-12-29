// Mailbox ring store for the home node (issue #185, phase 4). Pure C++
// over a byte-addressed backend, so tools/tests/home_link/ can run it on
// the host; the firmware backs it with a LittleFS file (mailbox.cpp).
//
// The file is an array of fixed slots. All integers little-endian.
//
//   off  size  field
//   0    1     state: 0xA5 = valid, anything else = free
//   1    1     raw length (1..255)
//   2    4     sequence number (higher = newer)
//   6    4     id (first 4 bytes of SHA-256 over the MeshCore payload)
//   10   4     stored at, unix seconds (0 = clock unset)
//   14   255   raw MeshCore packet as received (header, path, payload)
//   269  1     sender group (the DM's src_hash; 0 in files from older
//              firmware, which only weakens the quota for those entries)
//   270  2     padding
//
// When every slot is full the oldest entry is overwritten. With a group
// quota set, a sender group at its quota overwrites its own oldest entry
// instead, so one source hash cannot push out everyone else's mail. The id is the
// same on every home node that heard the packet, so peers can delete a
// shared copy by id.
#pragma once

#include <cstddef>
#include <cstdint>
#include <vector>

namespace ezmbox {

constexpr size_t kSlotLen = 272;
constexpr size_t kMaxRaw = 255;
constexpr uint8_t kStateValid = 0xA5;

class Backend {
public:
    virtual ~Backend() = default;
    virtual bool read(size_t off, uint8_t* buf, size_t n) = 0;
    virtual bool write(size_t off, const uint8_t* buf, size_t n) = 0;
    // Commits buffered writes. Called once per store operation.
    virtual bool sync() { return true; }
};

struct Entry {
    uint32_t id;
    uint32_t seq;
    uint32_t storedAt;
    uint16_t slot;
    uint8_t group;
};

class Store {
public:
    Store(Backend& backend, size_t slots) : _b(backend), _slots(slots) {}
    // Most entries one sender group may hold (0 = no limit).
    void setGroupQuota(size_t n) { _groupQuota = n; }

    // Rebuilds the in-RAM index by scanning every slot.
    bool load();
    // Stores a packet. Returns false for a duplicate id, an empty or
    // oversized packet, or a write failure.
    bool put(uint32_t id, uint32_t storedAt, const uint8_t* raw, size_t len, uint8_t group = 0);
    bool has(uint32_t id) const;
    bool remove(uint32_t id);
    // Reads the raw packet of `id`; returns its length or 0.
    size_t read(uint32_t id, uint8_t* raw, size_t cap, uint32_t* storedAt = nullptr);
    // Drops entries stored more than maxAgeSec before nowUnix. Entries
    // with an unset clock (storedAt 0) and calls with nowUnix 0 are left
    // alone. Returns the number dropped.
    size_t expire(uint32_t nowUnix, uint32_t maxAgeSec);
    void clear();

    size_t count() const { return _index.size(); }
    size_t capacity() const { return _slots; }
    // Entries oldest first.
    std::vector<Entry> list() const;

private:
    bool freeSlot(uint16_t slot);
    Backend& _b;
    size_t _slots;
    size_t _groupQuota = 0;
    uint32_t _nextSeq = 1;
    std::vector<Entry> _index;
};

// id = first 4 bytes (LE) of SHA-256(payload)
uint32_t entryId(bool (*sha256)(const uint8_t*, size_t, uint8_t[32]), const uint8_t* payload,
                 size_t len);

// Mailbox filter on the two cleartext DM bytes: TXT_MSG payload whose
// dest_hash is the owner's and whose src_hash is in the contact set
// (bitmap of 256 path hashes).
bool wantsPacket(uint8_t ownerHash, const uint8_t contactBits[32], uint8_t payloadType,
                 const uint8_t* payload, size_t payloadLen);

}  // namespace ezmbox
