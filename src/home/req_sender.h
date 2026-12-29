// Sender lookup for ezOS REQs addressed to the home node.
//
// A REQ names its sender only by the first pubkey byte, so the node tries
// the shared secret of every key with that byte. Heard nodes are not
// enough: a T-Deck with auto-advert off (the default) may never have been
// heard, or may have been evicted from the capped node store, yet its
// owner/admin key is always in the admin list. Admin keys are therefore
// candidates too, after the heard nodes and without duplicates.
//
// Pure, no hardware headers, so the host tests can build it.
#pragma once

#include <stddef.h>
#include <stdint.h>
#include <string.h>

namespace reqsender {

// Writes up to `cap` candidate pubkeys whose first byte is `src` into
// `out`: matching `nodes` first, then matching `admins` that are not
// already listed. Returns the number written.
inline size_t candidates(uint8_t src, const uint8_t* const* nodes, size_t nNodes,
                         const uint8_t* const* admins, size_t nAdmins, const uint8_t** out,
                         size_t cap) {
    size_t n = 0;
    for (size_t i = 0; i < nNodes && n < cap; i++) {
        if (nodes[i] && nodes[i][0] == src) out[n++] = nodes[i];
    }
    for (size_t i = 0; i < nAdmins && n < cap; i++) {
        const uint8_t* a = admins[i];
        if (!a || a[0] != src) continue;
        bool dup = false;
        for (size_t j = 0; j < n && !dup; j++) dup = memcmp(out[j], a, 32) == 0;
        if (!dup) out[n++] = a;
    }
    return n;
}

}  // namespace reqsender
