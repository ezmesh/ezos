// Free-space guard for LittleFS (/fs).
//
// LittleFS asserts (lfs_bd_prog) and panics when a create or truncate runs
// out of blocks for its copy-on-write metadata, so a full /fs used to crash
// the device inside fopen() instead of returning an error (issue #604).
// Every write-mode open of a LittleFS file checks littleFsHasRoom() first
// and fails like any other I/O error when the reserve would be eaten into.
//
// Measuring the free space walks the whole filesystem (about a second, see
// fs_budget.h), so the check measures once and then counts down a budget.
// Code that writes to LittleFS after a checked open must report the bytes
// with noteWrite(), or the budget overestimates what is left.
#pragma once

#include <LittleFS.h>
#include <cstddef>
#include <cstring>
#include "fs_budget.h"

namespace fs_reserve {

// Blocks LittleFS needs to commit a metadata change (directory pair plus a
// data block). 4 KiB blocks on the ESP32 partition.
constexpr size_t kReserveBytes = 4 * 4096;

// True when `mode` opens for writing ("w", "a", "r+", ...).
inline bool isWriteMode(const char* mode) {
    return mode && (strchr(mode, 'w') || strchr(mode, 'a') || strchr(mode, '+'));
}

inline Budget& budget() {
    static Budget b;
    return b;
}

// Number of times the free space was really measured, for
// ez.storage.get_flash_info() and the tests.
inline uint32_t& measureCount() {
    static uint32_t n = 0;
    return n;
}

// True when LittleFS has at least kReserveBytes + `extra` free. Counts
// as one write-mode open against the budget.
inline bool littleFsHasRoom(size_t extra = 0) {
    if (budget().tryOpen(extra)) return true;
    size_t total = LittleFS.totalBytes();
    size_t used = LittleFS.usedBytes();
    measureCount()++;
    size_t free = used >= total ? 0 : total - used;
    return budget().measured(free, kReserveBytes + extra);
}

// Report `bytes` written to a LittleFS file. `fs` is the filesystem the
// file is on; writes to anything else (SD card) are ignored.
inline void noteWrite(const fs::FS* fs, size_t bytes) {
    if (fs == &LittleFS) budget().wrote(bytes);
}

}  // namespace fs_reserve
