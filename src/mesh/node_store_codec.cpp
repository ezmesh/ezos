#include "node_store.h"
#include "node_info.h"
#include "../util/emoji_text.h"
#include <Arduino.h>
#include <algorithm>
#include <cstring>
#include <ctime>

namespace {

// time(NULL) returns seconds since 1970 from the system clock. Before
// NTP/GPS sync, the clock sits in 1970 (tm_year < 70 / 120). We treat
// "year >= 2020" as the threshold for a trustworthy unix time, matching
// l_system_get_time_unix in src/lua/bindings/system_bindings.cpp.
uint32_t currentUnixOrZero() {
    time_t now;
    time(&now);
    struct tm tinfo;
    gmtime_r(&now, &tinfo);
    if (tinfo.tm_year < 120) return 0;
    return static_cast<uint32_t>(now);
}

// Little-endian writers/readers. ESP32 is LE so memcpy would work, but
// going through these makes the on-disk format endian-independent
// should the codebase ever move.
void writeU16(std::vector<uint8_t>& buf, uint16_t v) {
    buf.push_back(v & 0xFF);
    buf.push_back((v >> 8) & 0xFF);
}
void writeU32(std::vector<uint8_t>& buf, uint32_t v) {
    buf.push_back(v & 0xFF);
    buf.push_back((v >> 8) & 0xFF);
    buf.push_back((v >> 16) & 0xFF);
    buf.push_back((v >> 24) & 0xFF);
}
void writeF32(std::vector<uint8_t>& buf, float f) {
    uint32_t u;
    std::memcpy(&u, &f, sizeof(u));
    writeU32(buf, u);
}

bool readU16(const uint8_t*& p, const uint8_t* end, uint16_t& out) {
    if (end - p < 2) return false;
    out = uint16_t(p[0]) | (uint16_t(p[1]) << 8);
    p += 2;
    return true;
}
bool readU32(const uint8_t*& p, const uint8_t* end, uint32_t& out) {
    if (end - p < 4) return false;
    out = uint32_t(p[0]) | (uint32_t(p[1]) << 8) |
          (uint32_t(p[2]) << 16) | (uint32_t(p[3]) << 24);
    p += 4;
    return true;
}
bool readF32(const uint8_t*& p, const uint8_t* end, float& out) {
    uint32_t u;
    if (!readU32(p, end, u)) return false;
    std::memcpy(&out, &u, sizeof(out));
    return true;
}

}  // namespace

std::vector<uint8_t> NodeStore::serialize(const std::vector<NodeInfo>& nodes,
                                          size_t cap) {
    // Header: [magic:4][version:2][count:2]
    // Per node:
    //   [pathHash:1][role:1][flags:1][nameLen:1]
    //   [advertTimestamp:4][lastSeenUnix:4]
    //   [pubKey:32 if hasPublicKey, else absent]
    //   [lat:4][lon:4 if hasLocation, else absent]
    //   [name:nameLen]
    //
    // flags bit 0 = hasPublicKey, bit 1 = hasLocation, bit 2 = sigValid. Variable-size
    // sections keyed off flags keep the per-node footprint small for
    // the common case (NVS-friendly).

    // Build a working copy of indices sorted newest-first by lastSeen
    // (local millis() observation time), so the truncation step keeps
    // the entries we heard most recently. Deliberately not sorted by
    // advertTimestamp: that field is peer-chosen and a node with a
    // future-dated or wrap-around ADVERT would always survive
    // truncation over genuinely-fresh local observations.
    std::vector<size_t> idx;
    idx.reserve(nodes.size());
    for (size_t i = 0; i < nodes.size(); ++i) idx.push_back(i);
    std::sort(idx.begin(), idx.end(),
              [&](size_t a, size_t b) {
                  // Signature-verified entries are kept ahead of unsigned
                  // ones, so a burst of unsigned ADVERTs cannot push known
                  // peers out of the saved set.
                  if (nodes[a].sigValid != nodes[b].sigValid) return nodes[a].sigValid;
                  return nodes[a].lastSeen > nodes[b].lastSeen;
              });
    if (idx.size() > cap) idx.resize(cap);

    std::vector<uint8_t> buf;
    buf.reserve(8 + idx.size() * 64);

    writeU32(buf, kMagic);
    writeU16(buf, kVersion);
    writeU16(buf, static_cast<uint16_t>(idx.size()));

    uint32_t nowUnix = currentUnixOrZero();

    for (size_t k : idx) {
        const NodeInfo& n = nodes[k];

        uint8_t flags = 0;
        if (n.hasPublicKey) flags |= 0x01;
        if (n.hasLocation)  flags |= 0x02;
        // Bit 2: the entry's identity came from a signed ADVERT. Older
        // firmware ignores the bit; the record layout is unchanged.
        if (n.sigValid && n.hasPublicKey) flags |= 0x04;

        uint8_t nameLen = static_cast<uint8_t>(strnlen(n.name, MAX_NODE_NAME));

        // lastSeenUnix is derived from "how long ago lastSeen was" in
        // millis() and the current wall clock. If the wall clock is
        // unset, persist 0 -- deserialize()'s aging check skips entries
        // with lastSeenUnix == 0, so they survive across reboots until
        // a synced-clock save can re-stamp them. Falling back to
        // n.advertTimestamp here would be wrong: the peer-stamped
        // value is unrelated to when *we* last heard the node, so on
        // the next boot with a synced clock the 7-day aging check
        // could evict a freshly-heard node whose peer happened to
        // stamp an old ADVERT.
        uint32_t lastSeenUnix = n.restoredSeenUnix;
        if (lastSeenUnix == 0 && nowUnix > 0) {
            uint32_t ageMs = millis() - n.lastSeen;
            uint32_t ageSec = ageMs / 1000;
            lastSeenUnix = (nowUnix > ageSec) ? (nowUnix - ageSec) : 0;
        }

        buf.push_back(n.pathHash);
        buf.push_back(n.role);
        buf.push_back(flags);
        buf.push_back(nameLen);
        writeU32(buf, n.advertTimestamp);
        writeU32(buf, lastSeenUnix);
        if (n.hasPublicKey) {
            buf.insert(buf.end(), n.publicKey,
                       n.publicKey + ED25519_PUBLIC_KEY_SIZE);
        }
        if (n.hasLocation) {
            writeF32(buf, n.latitude);
            writeF32(buf, n.longitude);
        }
        if (nameLen > 0) {
            buf.insert(buf.end(),
                       reinterpret_cast<const uint8_t*>(n.name),
                       reinterpret_cast<const uint8_t*>(n.name) + nameLen);
        }
    }

    return buf;
}

bool NodeStore::deserialize(const uint8_t* data, size_t len,
                            std::vector<NodeInfo>& outNodes) {
    const uint8_t* p = data;
    const uint8_t* end = data + len;

    uint32_t magic = 0;
    uint16_t version = 0;
    uint16_t count = 0;
    if (!readU32(p, end, magic)) return false;
    if (magic != kMagic) return false;
    if (!readU16(p, end, version)) return false;
    if (version != kVersion) return false;
    if (!readU16(p, end, count)) return false;

    uint32_t nowUnix = currentUnixOrZero();
    uint32_t nowMs = millis();

    outNodes.clear();
    // The header count comes from storage and may be corrupt. Each record
    // is at least 12 bytes, so never reserve more than the blob can hold,
    // nor more than the largest store we ever write.
    size_t maxByLen = static_cast<size_t>(end - p) / 12;
    size_t want = count;
    if (want > maxByLen) want = maxByLen;
    if (want > kSdMaxNodes) want = kSdMaxNodes;
    outNodes.reserve(want);

    for (uint16_t i = 0; i < count; ++i) {
        if (end - p < 12) return false;
        uint8_t pathHash = *p++;
        uint8_t role     = *p++;
        uint8_t flags    = *p++;
        uint8_t nameLen  = *p++;

        uint32_t advertTimestamp = 0;
        uint32_t lastSeenUnix = 0;
        if (!readU32(p, end, advertTimestamp)) return false;
        if (!readU32(p, end, lastSeenUnix)) return false;

        NodeInfo node{};
        node.pathHash = pathHash;
        node.role = role;
        node.advertTimestamp = advertTimestamp;
        node.hasPublicKey = (flags & 0x01) != 0;
        node.hasLocation  = (flags & 0x02) != 0;
        node.sigValid     = node.hasPublicKey && (flags & 0x04) != 0;
        // Routing metrics describe the last packet, not the node;
        // explicitly zero them so callers don't see stale numbers
        // from before the reboot. The next ADVERT will refill them.
        node.lastRssi = 0.0f;
        node.lastSnr  = 0.0f;
        node.hopCount = 0;

        if (node.hasPublicKey) {
            if (end - p < (int)ED25519_PUBLIC_KEY_SIZE) return false;
            std::memcpy(node.publicKey, p, ED25519_PUBLIC_KEY_SIZE);
            p += ED25519_PUBLIC_KEY_SIZE;
        } else {
            std::memset(node.publicKey, 0, ED25519_PUBLIC_KEY_SIZE);
        }

        if (node.hasLocation) {
            if (!readF32(p, end, node.latitude)) return false;
            if (!readF32(p, end, node.longitude)) return false;
        } else {
            node.latitude = 0.0f;
            node.longitude = 0.0f;
        }

        if (end - p < nameLen) return false;
        size_t copy = nameLen;
        if (copy > MAX_NODE_NAME) copy = MAX_NODE_NAME;
        if (copy > 0) std::memcpy(node.name, p, copy);
        node.name[copy] = '\0';
        // Names originate in peer-sent ADVERTs and may contain any bytes.
        // Keep printable ASCII and well-formed UTF-8 emoji (the renderer
        // draws those, see src/util/emoji_text.h); every other byte becomes
        // '?' so a hand-edited blob or an older-firmware save can't poison
        // the rendering pipeline. A sequence cut by the MAX_NODE_NAME
        // truncation is not well-formed and turns into '?' too. (The same
        // fix at the updateNode() seam would catch live ADVERTs -- out of
        // scope here.)
        for (size_t i = 0; i < copy;) {
            uint32_t cp;
            size_t l = emoji_text::decode(node.name + i, copy - i, &cp);
            bool keep = (l == 1) ? (cp >= 0x20 && cp <= 0x7E)
                                 : (emoji_text::isEmojiRange(cp) || emoji_text::isModifier(cp) ||
                                    emoji_text::isRegionalIndicator(cp));
            if (!keep) {
                for (size_t k = 0; k < l; k++) node.name[i + k] = '?';
            }
            i += l;
        }
        if (nameLen == 0) {
            // Synthesise a name from the path hash, matching the
            // updateNode() fallback so downstream code doesn't trip on
            // empty names.
            snprintf(node.name, MAX_NODE_NAME, "%02X", pathHash);
        }
        p += nameLen;

        // Aging: drop entries older than 7 days. Only enforceable when
        // the wall clock is trustworthy; if it isn't, keep everything
        // and let the next save (which will likely have a synced clock)
        // do the eviction.
        if (nowUnix > 0 && lastSeenUnix > 0 &&
            nowUnix > lastSeenUnix &&
            (nowUnix - lastSeenUnix) > kMaxAgeSeconds) {
            continue;
        }

        // Re-stamp lastSeen as a millis() value far enough in the past
        // to reflect the persisted unix age. Clamp at "0 millis() of
        // this boot" to avoid wrap-around or future-dated values.
        if (nowUnix > 0 && lastSeenUnix > 0 && lastSeenUnix <= nowUnix) {
            uint32_t ageSec = nowUnix - lastSeenUnix;
            uint64_t ageMs64 = uint64_t(ageSec) * 1000ULL;
            if (ageMs64 > nowMs) {
                node.lastSeen = 0;
            } else {
                node.lastSeen = nowMs - static_cast<uint32_t>(ageMs64);
            }
        } else {
            // No usable wall clock: push lastSeen to the start of this
            // boot. Age will then be reported as "uptime", which is the
            // best honest answer we can give.
            node.lastSeen = 0;
        }

        node.restoredSeenUnix = lastSeenUnix;
        outNodes.push_back(node);
    }

    return true;
}

