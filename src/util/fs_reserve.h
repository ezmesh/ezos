// Free-space guard for LittleFS (/fs).
//
// LittleFS asserts (lfs_bd_prog) and panics when a create or truncate runs
// out of blocks for its copy-on-write metadata, so a full /fs used to crash
// the device inside fopen() instead of returning an error (issue #604).
// Every write-mode open of a LittleFS file checks littleFsHasRoom() first
// and fails like any other I/O error when the reserve would be eaten into.
#pragma once

#include <LittleFS.h>
#include <cstddef>
#include <cstring>

namespace fs_reserve {

// Blocks LittleFS needs to commit a metadata change (directory pair plus a
// data block). 4 KiB blocks on the ESP32 partition.
constexpr size_t kReserveBytes = 4 * 4096;

// True when `mode` opens for writing ("w", "a", "r+", ...).
inline bool isWriteMode(const char* mode) {
    return mode && (strchr(mode, 'w') || strchr(mode, 'a') || strchr(mode, '+'));
}

// True when LittleFS has at least kReserveBytes + `extra` free.
inline bool littleFsHasRoom(size_t extra = 0) {
    size_t total = LittleFS.totalBytes();
    size_t used = LittleFS.usedBytes();
    if (used >= total) return false;
    return total - used >= kReserveBytes + extra;
}

}  // namespace fs_reserve
