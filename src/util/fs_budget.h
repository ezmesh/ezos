// Write budget that stands in for a LittleFS free-space measurement.
//
// LittleFS has no free-block counter: LittleFS.usedBytes() (lfs_fs_size)
// walks every metadata pair and every file's block list. On a T-Deck with
// 1.3 MB in use that takes 0.8 s at 240 MHz and 1.5 s at 80 MHz, and the
// loop task, which also services the radio, is blocked for all of it.
// Checking the free space on every write-mode open therefore turned a
// 500-byte write into a one-second stall.
//
// A measurement is instead turned into a budget: half of the space above
// the reserve. Every write-mode open and every byte written afterwards is
// charged against it, and the filesystem is only measured again once the
// budget cannot cover the next open. Deletes are not credited, so the
// budget can only underestimate the free space. Close to full the budget
// is small and the check measures on almost every open, as before.
//
// No hardware headers: tools/tests/fs_budget runs this on the host.
#pragma once

#include <atomic>
#include <cstddef>
#include <cstdint>

namespace fs_reserve {

class Budget {
public:
    // LittleFS block size on the ESP32 partition.
    static constexpr size_t kBlock = 4096;
    // Charged per write-mode open: a create or truncate can allocate a new
    // metadata pair before a single data byte is written.
    static constexpr size_t kOpenCharge = 2 * kBlock;

    // Starts a new budget from a measurement. `freeBytes` is the measured
    // free space and `needBytes` what this open must leave untouched (the
    // reserve plus the caller's extra). Returns false, with no budget,
    // when the measurement does not cover `needBytes`.
    bool measured(size_t freeBytes, size_t needBytes) {
        if (freeBytes < needBytes) {
            _left.store(0);
            return false;
        }
        size_t half = (freeBytes - needBytes) / 2;
        if (half > size_t(INT32_MAX)) half = size_t(INT32_MAX);
        _left.store(int32_t(half) - int32_t(kOpenCharge));
        return true;
    }

    // Charges one write-mode open that needs `extraBytes` on top of the
    // reserve. Returns false when the budget cannot cover it; the caller
    // then measures the filesystem and calls measured().
    bool tryOpen(size_t extraBytes) {
        if (extraBytes > size_t(INT32_MAX) - kOpenCharge) return false;
        const int32_t need = int32_t(extraBytes + kOpenCharge);
        if (_left.load() < need) return false;
        _left.fetch_sub(int32_t(kOpenCharge));
        return true;
    }

    // Charges `bytes` written to the filesystem, rounded up to whole
    // blocks plus one for the file's block list.
    void wrote(size_t bytes) {
        if (bytes == 0) return;
        size_t blocks = (bytes + kBlock - 1) / kBlock + 1;
        size_t charge = blocks * kBlock;
        if (charge > size_t(INT32_MAX)) charge = size_t(INT32_MAX);
        // Clamp instead of wrapping when a burst of large writes
        // overdraws the budget.
        int32_t cur = _left.load();
        int32_t next;
        do {
            next = cur < INT32_MIN + int32_t(charge) ? INT32_MIN : cur - int32_t(charge);
        } while (!_left.compare_exchange_weak(cur, next));
    }

    // Forget the budget, e.g. after a format; the next open measures.
    void invalidate() { _left.store(0); }

    // Bytes that may still be written before the next measurement.
    int32_t left() const { return _left.load(); }

private:
    // Loop task, async_io worker and the panic handler all open files.
    std::atomic<int32_t> _left{0};
};

}  // namespace fs_reserve
