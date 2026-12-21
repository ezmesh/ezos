// Repeater forwarding policy ported from upstream MeshCore (pinned in
// upstream.h). Header-only and free of Arduino dependencies so
// tools/tests/mesh_relay/ and the fuzz harness can compile it on the host;
// MeshCore (meshcore.cpp) supplies the radio airtime, the RNG and the hash.
//
// Upstream references (MeshCore a2921870):
//   retransmit delays   examples/simple_repeater/MyMesh.cpp:675-681
//   delay defaults      examples/simple_repeater/MyMesh.cpp:1029-1030
//   flood hop limits    src/helpers/RoutingPolicy.h:15-23,
//                       defaults MyMesh.cpp:1042-1044
//   loop detection      examples/simple_repeater/MyMesh.cpp:524-539,571-584,
//                       default LOOP_DETECT_MINIMAL (MyMesh.cpp:1047)
//   TRACE relay         src/Mesh.cpp:41-66
//   seen-table hash     src/Packet.cpp:41-49
//   DIRECT ACK forward  src/Mesh.cpp:75-110, 334-342, 359-401
#pragma once

#include <cstddef>
#include <cstdint>
#include <cstring>

#include "packet.h"

namespace relay {

enum class LoopDetect : uint8_t { Off = 0, Minimal = 1, Moderate = 2, Strict = 3 };

// Per-node forwarding settings. Defaults are upstream's simple_repeater
// defaults; the home node overrides them from NVS (home_config.cpp).
struct Policy {
    float txDelayFactor = 0.5f;        // FLOOD repeat: random 0..5 * airtime * factor
    float directTxDelayFactor = 0.3f;  // DIRECT forward: same formula
    uint8_t floodMax = 64;             // any FLOOD with this many hops is not repeated
    uint8_t floodMaxUnscoped = 64;     // ... unscoped FLOOD (or transport code 0)
    uint8_t floodMaxAdvert = 8;        // ... ADVERT
    LoopDetect loopDetect = LoopDetect::Minimal;
};

// Upper bound of the random retransmit delay: 5 * (airtime * factor), as
// upstream getRetransmitDelay / getDirectRetransmitDelay. The caller draws
// uniformly from [0, bound]. airtimeMs is the estimated airtime of the
// packet as it will be sent (path bytes + payload + 2).
inline uint32_t retransmitDelayBound(uint32_t airtimeMs, float factor) {
    if (!(factor > 0.0f)) return 0;
    uint32_t t = (uint32_t)((float)airtimeMs * factor);
    return 5 * t;
}

// Bytes upstream feeds its airtime estimate for a retransmit delay:
// getPathByteLen() + payload_len + 2 (header and path length byte).
inline size_t delayAirtimeBytes(const MeshPacket& p) { return (size_t)p.pathLen + p.payloadLen + 2; }

inline bool isFloodRoute(const MeshPacket& p) {
    uint8_t rt = p.getRouteType();
    return rt == RouteType::FLOOD || rt == RouteType::TRANSPORT_FLOOD;
}

inline bool isDirectRoute(const MeshPacket& p) {
    uint8_t rt = p.getRouteType();
    return rt == RouteType::DIRECT || rt == RouteType::TRANSPORT_DIRECT;
}

// Upstream mesh::isFloodHopLimitExceeded. `hops` counts the relays already
// in the path, before we would append ourselves.
inline bool floodHopLimitExceeded(const MeshPacket& p, const Policy& pol) {
    uint8_t hops = p.hopCount();
    if (hops >= pol.floodMax) return true;
    uint8_t rt = p.getRouteType();
    if (rt == RouteType::FLOOD && hops >= pol.floodMaxUnscoped) return true;
    if (rt == RouteType::TRANSPORT_FLOOD && p.transportCodes[0] == 0 && hops >= pol.floodMaxUnscoped) {
        return true;
    }
    if (p.getPayloadType() == PayloadType::ADVERT && hops >= pol.floodMaxAdvert) return true;
    return false;
}

// Upstream MyMesh::isLooped: how often may our own hash already appear in
// the path before a FLOOD counts as looping? Indexed by path hash size.
// Short hashes collide with other nodes, so 1-byte paths never count.
inline bool isLooped(const MeshPacket& p, const uint8_t* selfPubKey, LoopDetect mode) {
    static const uint8_t kMinimal[]  = {0, 4, 2, 1};
    static const uint8_t kModerate[] = {0, 2, 1, 1};
    static const uint8_t kStrict[]   = {0, 1, 1, 1};
    const uint8_t* maxima;
    switch (mode) {
        case LoopDetect::Minimal: maxima = kMinimal; break;
        case LoopDetect::Moderate: maxima = kModerate; break;
        case LoopDetect::Strict: maxima = kStrict; break;
        default: return false;
    }
    uint8_t hs = p.pathHashSize;
    if (hs < 1 || hs > 3) return false;
    uint8_t n = 0;
    for (size_t i = 0; i + hs <= p.pathLen; i += hs) {
        if (memcmp(p.path + i, selfPubKey, hs) == 0) n++;
    }
    return n >= maxima[hs];
}

// Upstream allowPacketForward for FLOOD packets, minus the region check
// (region_scope.h handles that separately).
inline bool floodForwardPolicyAllows(const MeshPacket& p, const uint8_t* selfPubKey, const Policy& pol) {
    if (!isFloodRoute(p)) return false;
    if (floodHopLimitExceeded(p, pol)) return false;
    if (isLooped(p, selfPubKey, pol.loopDetect)) return false;
    return true;
}

// Upstream Packet::calculatePacketHash input: payload type, then (TRACE
// only) the path length byte, then the payload. A TRACE revisits nodes
// on its return leg, so the hop count is what tells the legs apart.
// `withPathLen` forces the path length in for other packets too (used by
// MeshCore for the per-hop DIRECT receive table). Returns bytes written;
// `out` must hold 2 + MAX_PACKET_PAYLOAD.
inline size_t seenKeyInput(const MeshPacket& p, uint8_t* out, bool withPathLen = false) {
    size_t n = 0;
    uint8_t t = p.getPayloadType();
    out[n++] = t;
    if (t == PayloadType::TRACE || withPathLen) {
        uint8_t hs = p.pathHashSize ? p.pathHashSize : 1;
        out[n++] = (uint8_t)(((hs - 1) << 6) | (p.hopCount() & 0x3F));
    }
    memcpy(out + n, p.payload, p.payloadLen);
    return n + p.payloadLen;
}

// TRACE (upstream Mesh.cpp:41-66). The payload is
// [tag:4][auth:4][flags:1][route hashes...]; flags bits 0-1 give the
// route hash size as 1 << n bytes. The packet path collects one SNR byte
// per relay, so the next relay's hash sits at payload offset
// 9 + (hops << n).
enum class TraceStep : uint8_t { Drop, EndOfPath, Forward };

constexpr size_t kTraceHeader = 9;

inline TraceStep traceStep(const MeshPacket& p, const uint8_t* selfPubKey) {
    if (p.getPayloadType() != PayloadType::TRACE || !isDirectRoute(p)) return TraceStep::Drop;
    if (p.pathHashSize != 1 || p.pathLen >= MAX_PATH_HOPS) return TraceStep::Drop;
    if (p.payloadLen < kTraceHeader) return TraceStep::Drop;
    uint8_t pathSz = p.payload[8] & 0x03;
    size_t len = p.payloadLen - kTraceHeader;
    size_t offset = (size_t)p.pathLen << pathSz;
    if (offset >= len) return TraceStep::EndOfPath;
    size_t hashLen = (size_t)1 << pathSz;
    if (hashLen > PUB_KEY_SIZE || offset + hashLen > len) return TraceStep::Drop;
    if (memcmp(p.payload + kTraceHeader + offset, selfPubKey, hashLen) != 0) return TraceStep::Drop;
    return TraceStep::Forward;
}

// Append this hop's SNR (dB * 4, signed) to a TRACE path, as upstream does
// before retransmitting. Returns false when the path is full.
inline bool traceAppendSnr(MeshPacket& p, float snrDb) {
    if (p.pathHashSize != 1 || p.pathLen >= MAX_PATH_HOPS) return false;
    float v = snrDb * 4.0f;
    if (v > 127.0f) v = 127.0f;
    if (v < -128.0f) v = -128.0f;
    p.path[p.pathLen++] = (uint8_t)(int8_t)v;
    return true;
}

// True when a DIRECT packet names us as its next hop (first path entry).
inline bool isNextHop(const MeshPacket& p, const uint8_t* selfPubKey) {
    uint8_t hs = p.pathHashSize ? p.pathHashSize : 1;
    return isDirectRoute(p) && p.pathLen >= hs && memcmp(p.path, selfPubKey, hs) == 0;
}

// Upstream Mesh::removeSelfFromPath: drop the first path entry.
inline void removeFirstHop(MeshPacket& p) {
    uint8_t hs = p.pathHashSize ? p.pathHashSize : 1;
    if (p.pathLen < hs) return;
    memmove(p.path, p.path + hs, p.pathLen - hs);
    p.pathLen -= hs;
}

// Upstream Mesh::forwardMultipartDirect: only a multipart ACK is forwarded,
// unwrapped into a plain DIRECT ACK. `out` gets the ACK (same path, route
// DIRECT, no transport codes) and `remaining` the number of parts still to
// come. Returns false for any other multipart, which upstream drops.
inline bool unwrapMultipartAck(const MeshPacket& in, MeshPacket& out, uint8_t& remaining) {
    if (in.getPayloadType() != PayloadType::MULTIPART || in.payloadLen < 5) return false;
    if ((in.payload[0] & 0x0F) != PayloadType::ACK) return false;
    remaining = in.payload[0] >> 4;
    out = in;
    out.header = 0;
    out.setPayloadType(PayloadType::ACK);
    out.setRouteType(RouteType::DIRECT);
    out.transportCodes[0] = out.transportCodes[1] = 0;
    out.payloadLen = in.payloadLen - 1;
    memmove(out.payload, in.payload + 1, out.payloadLen);
    return true;
}

// Upstream Mesh::routeDirectRecvAcks re-creates a forwarded ACK with
// createAck(): type ACK, route DIRECT, version 0, no transport codes.
inline void normaliseDirectAck(MeshPacket& p) {
    p.header = 0;
    p.setPayloadType(PayloadType::ACK);
    p.setRouteType(RouteType::DIRECT);
    p.transportCodes[0] = p.transportCodes[1] = 0;
}

// Extra delay upstream adds before forwarding an unwrapped multipart ACK:
// the remaining parts are expected 300 ms apart.
inline uint32_t multipartAckExtraDelay(uint8_t remaining) { return ((uint32_t)remaining + 1) * 300; }

}  // namespace relay
