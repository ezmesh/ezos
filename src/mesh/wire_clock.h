// Timestamps this node puts on air (pure logic, no hardware headers,
// host-tested by tools/tests/wire_clock).
//
// Used for the ADVERT timestamp, the DM (TXT_MSG) and GRP_TXT plaintext
// timestamp and ezOS REQ tags. Requirements:
//   * Strictly increasing across calls AND reboots. Stock MeshCore
//     (BaseChatMesh::onAdvertRecv) drops an ADVERT whose timestamp is <=
//     the last one stored for that key, and ezOS's DM replay floor drops
//     DMs at or below it.
//   * Unique per call, so two identical messages sent in the same second
//     still produce different payloads (seen-table / ACK hash). Same idea
//     as upstream RTCClock::getCurrentTimeUnique().
//
// Two modes (pref `mesh_time`):
//   Clock   (default) -- max(last + 1, best epoch estimate). The estimate
//           is the wall clock when plausible (2024-01-01 .. 2037-12-31);
//           otherwise the persisted mark + uptime, or the newest signed
//           peer ADVERT timestamp + time since it was heard (upstream's
//           bootstrapRTCfromContacts). Without any of these: last + 1.
//   Counter -- never looks at clocks; last + 1 every time.
//
// Persistence: writing every value would wear flash, so the owner keeps a
// high-water mark `reserved` in NVS. Every value handed out is <=
// reserved; when the next value would pass it, reserved moves to
// value + kBlock and must be written before the value is used. After a
// reboot `last` starts at the persisted mark, so the next value exceeds
// anything sent before, at the cost of a jump of at most kBlock.
#pragma once
#include <stdint.h>

namespace wireclock {

enum class Mode : uint8_t { Clock = 0, Counter = 1 };

// 2024-01-01T00:00:00Z and 2038-01-01T00:00:00Z.
constexpr uint32_t kWallMin = 1704067200u;
constexpr uint32_t kWallMax = 2145916800u;
// Forward reservation per NVS write (seconds of clock time, or values).
constexpr uint32_t kBlock = 900;
// First counter value on a device that never persisted one. Earlier ezOS
// builds sent seconds of uptime as the ADVERT timestamp; starting above
// ~11 days of uptime keeps contacts that stored such a value from
// ignoring us.
constexpr uint32_t kCounterSeed = 1000000u;
// A peer timestamp more than this far ahead of our own estimate is
// ignored, so one peer with a wrong clock cannot drag us years ahead
// (values never come back down once handed out).
constexpr uint32_t kPeerMaxAhead = 86400u;

inline bool wallValid(uint32_t t) { return t >= kWallMin && t < kWallMax; }

struct State {
    uint32_t last = 0;      // last value handed out (or the restored mark)
    uint32_t reserved = 0;  // persisted high-water mark
    uint32_t bootMark = 0;  // mark restored at boot
    uint32_t peerTs = 0;    // newest plausible peer ADVERT timestamp
    uint32_t peerAt = 0;    // our uptime (s) when peerTs was heard

    // Restore from the persisted mark (0 = never written).
    void restore(uint32_t persisted) {
        *this = State();
        last = reserved = bootMark = persisted;
    }

    // Best epoch estimate without a valid wall clock, 0 when unknown.
    uint32_t estimate(uint32_t uptimeS) const {
        uint64_t e = 0;
        if (wallValid(bootMark)) e = (uint64_t)bootMark + uptimeS;
        if (peerTs) {
            uint64_t p = (uint64_t)peerTs + (uptimeS - peerAt);
            if (p > e) e = p;
        }
        return e < kWallMax ? (uint32_t)e : 0;
    }

    // Record a signature-verified peer ADVERT timestamp heard at uptimeS.
    void observePeer(uint32_t ts, uint32_t uptimeS) {
        if (!wallValid(ts)) return;
        uint32_t ours = estimate(uptimeS);
        if (ours && ts > ours && ts - ours > kPeerMaxAhead) return;
        if (ts > ours) { peerTs = ts; peerAt = uptimeS; }
    }

    // Next on-air timestamp. Sets *persist to the new mark the caller must
    // write before using the value, or 0 when no write is needed. Returns
    // 0 only when the 32-bit range is exhausted (caller must not send).
    uint32_t next(Mode mode, uint32_t wall, uint32_t uptimeS, uint32_t* persist) {
        *persist = 0;
        if (last == UINT32_MAX) return 0;
        uint32_t ts = last + 1;
        if (last == 0 && ts < kCounterSeed) ts = kCounterSeed;
        if (mode == Mode::Clock) {
            uint32_t cand = wallValid(wall) ? wall : estimate(uptimeS);
            if (cand > ts) ts = cand;
        }
        if (ts > reserved) {
            uint64_t r = (uint64_t)ts + kBlock;
            reserved = r > UINT32_MAX ? UINT32_MAX : (uint32_t)r;
            *persist = reserved;
        }
        last = ts;
        return ts;
    }
};

}  // namespace wireclock
