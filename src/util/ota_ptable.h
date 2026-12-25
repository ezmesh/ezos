#pragma once

// Decides whether a full-image OTA may overwrite the partition table
// from the running app (issue #442).
//
// The full OTA writes the new app into the inactive slot and points
// otadata at it using the partition table that is on flash *now*. If
// the downloaded table moves an app slot or otadata, the bootloader
// reads the new table on the next boot, looks for otadata and the app
// at the new offsets, finds neither, and the device no longer boots.
// So the table may only be replaced when every app slot and otadata
// keep their exact offset and size, and no other partition is placed
// on top of them or of the bootloader / table area. Other data
// partitions (nvs, spiffs, coredump, ...) may change: that can lose
// data but leaves the device bootable. Anything else has to go through
// the USB web flasher.
//
// Pure code, no hardware headers: tools/tests/ota_ptable builds it on
// the host.

#include <cstddef>
#include <cstdint>
#include <cstring>

namespace ota_ptable {

// ESP-IDF on-flash entry (esp_partition_info_t): 32 bytes,
// [magic:2 = AA 50][type:1][subtype:1][offset:4 LE][size:4 LE]
// [label:16][flags:4]. An MD5 row starts with EB EB, the end of the
// table with FF FF.
constexpr size_t kEntrySize = 32;
constexpr uint8_t kTypeApp = 0x00;
constexpr uint8_t kTypeData = 0x01;
constexpr uint8_t kSubtypeOtadata = 0x00;
constexpr uint8_t kSubtypeOtaMin = 0x10;  // ota_0
constexpr uint8_t kSubtypeOtaMax = 0x1F;  // ota_15
// Bootloader (0x0) and partition table (0x8000) end at 0x9000; no
// partition may start below it.
constexpr uint32_t kSystemEnd = 0x9000;
constexpr int kMaxEntries = 95;  // 3 KiB table / 32 bytes, minus the MD5 row

struct Entry {
    uint8_t type;
    uint8_t subtype;
    uint32_t offset;
    uint32_t size;
};

inline uint32_t rd32(const uint8_t* p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) |
           ((uint32_t)p[3] << 24);
}

// Parses a partition table image. Returns the number of entries, or -1
// when the table is malformed (bad magic, no end marker, too many
// entries, zero-size or wrapping entries).
inline int parse(const uint8_t* buf, size_t len, Entry* out, int max) {
    int n = 0;
    for (size_t off = 0; off + kEntrySize <= len; off += kEntrySize) {
        const uint8_t* e = buf + off;
        if (e[0] == 0xFF && e[1] == 0xFF) return n;
        if (e[0] == 0xEB && e[1] == 0xEB) continue;  // MD5 row
        if (e[0] != 0xAA || e[1] != 0x50) return -1;
        if (n >= max) return -1;
        Entry x{e[2], e[3], rd32(e + 4), rd32(e + 8)};
        if (x.size == 0 || x.offset + x.size < x.offset) return -1;
        out[n++] = x;
    }
    return -1;  // ran off the buffer without an end marker
}

inline bool isOtadata(const Entry& e) {
    return e.type == kTypeData && e.subtype == kSubtypeOtadata;
}

inline bool overlaps(const Entry& a, const Entry& b) {
    return a.offset < b.offset + b.size && b.offset < a.offset + a.size;
}

inline bool sameRegion(const Entry& a, const Entry& b) {
    return a.type == b.type && a.subtype == b.subtype && a.offset == b.offset &&
           a.size == b.size;
}

// Returns nullptr when writing `next` over `cur` keeps the device
// bootable with the new app at `targetOffset` (`appLen` bytes), or a
// short reason why it would not.
inline const char* writeRefusal(const uint8_t* cur, size_t curLen, const uint8_t* next,
                                size_t nextLen, uint32_t targetOffset, size_t appLen) {
    // Static: ~2.3 KiB would be a lot for the OTA download task stack.
    // Only called from that task, never concurrently.
    static Entry c[kMaxEntries], n[kMaxEntries];
    int nc = parse(cur, curLen, c, kMaxEntries);
    int nn = parse(next, nextLen, n, kMaxEntries);
    if (nc <= 0) return "current partition table unreadable";
    if (nn <= 0) return "new partition table malformed";

    // Every app partition and otadata must be kept exactly, in both
    // directions, so the old table's view used while writing the app
    // and otadata matches what the bootloader reads after the reboot,
    // and the previous slot stays bootable for rollback.
    int keptCur = 0, keptNext = 0;
    for (int i = 0; i < nc; i++) {
        if (c[i].type != kTypeApp && !isOtadata(c[i])) continue;
        keptCur++;
        bool found = false;
        for (int j = 0; j < nn; j++) found |= sameRegion(c[i], n[j]);
        if (!found) return isOtadata(c[i]) ? "otadata moves" : "app partition moves";
    }
    bool haveOtadata = false, haveTarget = false;
    for (int j = 0; j < nn; j++) {
        if (n[j].offset < kSystemEnd) return "partition overlaps bootloader or table";
        if (n[j].type == kTypeApp || isOtadata(n[j])) {
            keptNext++;
            haveOtadata |= isOtadata(n[j]);
            if (n[j].type == kTypeApp && n[j].offset == targetOffset &&
                n[j].subtype >= kSubtypeOtaMin && n[j].subtype <= kSubtypeOtaMax) {
                haveTarget = true;
                if (appLen > n[j].size) return "new app larger than its slot";
            }
        }
    }
    if (keptNext != keptCur) return "app partitions added or removed";
    if (!haveOtadata) return "new table has no otadata";
    if (!haveTarget) return "new table has no slot for the new app";

    // A data partition laid over an app slot or otadata would be
    // formatted on first use and wipe it.
    for (int i = 0; i < nn; i++) {
        if (n[i].type == kTypeApp || isOtadata(n[i])) continue;
        for (int j = 0; j < nn; j++) {
            if ((n[j].type == kTypeApp || isOtadata(n[j])) && overlaps(n[i], n[j]))
                return "data partition overlaps an app or otadata";
        }
    }
    return nullptr;
}

}  // namespace ota_ptable
