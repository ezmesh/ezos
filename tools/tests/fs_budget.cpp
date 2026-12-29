// Write budget behind the LittleFS free-space guard (src/util/fs_budget.h).
#include "../../src/util/fs_budget.h"
#include <cassert>
#include <cstdio>

using fs_reserve::Budget;

int main() {
    const size_t kReserve = 4 * 4096;
    const size_t MiB = 1024 * 1024;

    // No measurement yet: every open has to measure.
    Budget b;
    assert(!b.tryOpen(0));

    // Too little free space: refused, and no budget is left behind.
    assert(!b.measured(kReserve - 1, kReserve));
    assert(!b.tryOpen(0));
    assert(b.measured(kReserve, kReserve));
    // Exactly the reserve leaves nothing to spend: the next open measures.
    assert(!b.tryOpen(0));

    // 1 MiB above the reserve gives half of it, less the open that measured.
    assert(b.measured(kReserve + MiB, kReserve));
    assert(b.left() == int32_t(MiB / 2 - Budget::kOpenCharge));
    // Small writes go through without a new measurement.
    int opens = 0;
    while (b.tryOpen(0)) {
        b.wrote(500);   // charged as two blocks
        opens++;
        assert(opens < 1000);
    }
    // (512 KiB - the measuring open) / (8 KiB open + 8 KiB write), rounded up:
    // the size of a write is not known at open time, so the last one may
    // overdraw. That is what the unspent half of the spare space is for.
    assert(opens == 32);
    assert(size_t(opens + 1) * Budget::kOpenCharge + size_t(opens) * 2 * Budget::kBlock <= MiB);

    // A write larger than the budget overdraws it; the next open measures.
    assert(b.measured(kReserve + MiB, kReserve));
    assert(b.tryOpen(0));
    b.wrote(MiB);
    assert(b.left() < 0);
    assert(!b.tryOpen(0));

    // An open that needs more than is left is refused even with budget.
    assert(b.measured(kReserve + MiB, kReserve));
    assert(!b.tryOpen(MiB));
    assert(b.tryOpen(64 * 1024));

    // Huge values clamp instead of wrapping.
    assert(b.measured(size_t(-1), kReserve));
    assert(b.left() > 0);
    for (int i = 0; i < 4; ++i) b.wrote(size_t(-1) / 2);
    assert(b.left() < 0);
    assert(!b.tryOpen(size_t(-1)));

    b.measured(kReserve + MiB, kReserve);
    b.invalidate();
    assert(!b.tryOpen(0));

    puts("fs_budget tests passed");
}
