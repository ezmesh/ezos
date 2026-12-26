#include "mesh_link_proto.h"

#include <algorithm>
#include <cstring>

namespace ezmlink {
namespace {

const char kKeyLabel[] = "ezhome-mesh-v1";

void putU32(uint8_t* p, uint32_t v) {
    for (int i = 0; i < 4; i++) p[i] = (uint8_t)(v >> (8 * i));
}

uint32_t getU32(const uint8_t* p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

}  // namespace

bool deriveKey(HmacFn hmac, const uint8_t* secret, size_t secretLen, uint8_t key[32]) {
    return hmac(secret, secretLen, (const uint8_t*)kKeyLabel, sizeof(kKeyLabel) - 1, key);
}

size_t encode(HmacFn hmac, const uint8_t key[32], const Header& h, const uint8_t* payload,
              size_t payloadLen, uint8_t* out, size_t cap) {
    if (payloadLen > kMaxPayload) return 0;
    size_t total = kHeaderLen + payloadLen + kTagLen;
    if (total > cap) return 0;
    out[0] = kMagic0;
    out[1] = kMagic1;
    out[2] = kVersion;
    out[3] = h.type;
    memcpy(out + 4, h.sender, kIdLen);
    memcpy(out + 12, h.receiver, kIdLen);
    putU32(out + 20, h.boot);
    putU32(out + 24, h.seq);
    if (payloadLen) memcpy(out + kHeaderLen, payload, payloadLen);
    uint8_t mac[32];
    if (!hmac(key, 32, out, kHeaderLen + payloadLen, mac)) return 0;
    memcpy(out + kHeaderLen + payloadLen, mac, kTagLen);
    return total;
}

bool looksLikeFrame(const uint8_t* buf, size_t len) {
    return len >= kHeaderLen + kTagLen && buf[0] == kMagic0 && buf[1] == kMagic1 &&
           buf[2] == kVersion;
}

Decode decode(HmacFn hmac, const uint8_t key[32], const uint8_t* buf, size_t len, Frame& out) {
    if (len < kHeaderLen + kTagLen) return Decode::Short;
    if (buf[0] != kMagic0 || buf[1] != kMagic1) return Decode::BadMagic;
    if (buf[2] != kVersion) return Decode::BadVersion;
    if (len > kMaxFrame) return Decode::BadLength;
    size_t payloadLen = len - kHeaderLen - kTagLen;
    uint8_t mac[32];
    if (!hmac(key, 32, buf, kHeaderLen + payloadLen, mac)) return Decode::BadTag;
    uint8_t diff = 0;
    const uint8_t* tag = buf + kHeaderLen + payloadLen;
    for (size_t i = 0; i < kTagLen; i++) diff |= (uint8_t)(mac[i] ^ tag[i]);
    if (diff) return Decode::BadTag;
    out.type = buf[3];
    memcpy(out.sender, buf + 4, kIdLen);
    memcpy(out.receiver, buf + 12, kIdLen);
    out.boot = getU32(buf + 20);
    out.seq = getU32(buf + 24);
    out.payload = buf + kHeaderLen;
    out.payloadLen = payloadLen;
    return Decode::Ok;
}

Replay::Verdict Replay::check(uint32_t boot, uint32_t seq, bool& adoptedBoot) {
    adoptedBoot = false;
    if (boot < _boot) return Verdict::OldBoot;
    if (boot > _boot) {
        _boot = boot;
        _win.reset();
        adoptedBoot = true;
    }
    return _win.accept(seq) ? Verdict::Ok : Verdict::Replay;
}

void MinuteBucket::refill(uint32_t nowMs) {
    const uint64_t cap = (uint64_t)_burst * 60000;
    if (!_init) {
        _init = true;
        _last = nowMs;
        _micro = cap;
    }
    uint32_t elapsed = nowMs - _last;
    _last = nowMs;
    uint64_t total = _micro + (uint64_t)elapsed * _perMin;
    _micro = total > cap ? cap : total;
}

bool MinuteBucket::canTake(uint32_t nowMs, uint32_t n) {
    refill(nowMs);
    return _micro >= (uint64_t)n * 60000;
}

bool MinuteBucket::take(uint32_t nowMs, uint32_t n) {
    if (!canTake(nowMs, n)) return false;
    _micro -= (uint64_t)n * 60000;
    return true;
}

size_t splitPut(const uint8_t* put, size_t len, uint8_t xfer, Piece out[kMaxParts]) {
    if (len <= kPutHdr || len > kMaxPutPayload) return 0;
    if (len <= kMaxPayload) {
        out[0].type = kTypePut;
        memcpy(out[0].data, put, len);
        out[0].len = len;
        return 1;
    }
    size_t first = (len + 1) / 2;  // both parts under kPartChunk
    size_t sizes[2] = {first, len - first};
    size_t off = 0;
    for (size_t i = 0; i < 2; i++) {
        out[i].type = kTypePart;
        out[i].data[0] = xfer;
        out[i].data[1] = (uint8_t)i;
        out[i].data[2] = 2;
        memcpy(out[i].data + kPartHdr, put + off, sizes[i]);
        out[i].len = kPartHdr + sizes[i];
        off += sizes[i];
    }
    return 2;
}

bool Reassembler::add(const uint8_t* part, size_t len, uint32_t nowMs, uint8_t* out, size_t& outLen) {
    if (len <= kPartHdr || len > kPartHdr + kPartChunk) return false;
    uint8_t xfer = part[0], index = part[1], count = part[2];
    if (count < 1 || count > kMaxParts || index >= count) return false;
    if (_active && (xfer != _xfer || count != _count || nowMs - _started > kTimeoutMs)) {
        _dropped++;
        _active = false;
    }
    if (!_active) {
        _active = true;
        _xfer = xfer;
        _count = count;
        _have = 0;
        _started = nowMs;
    }
    _len[index] = len - kPartHdr;
    memcpy(_buf[index], part + kPartHdr, _len[index]);
    _have |= (uint8_t)(1u << index);
    if (_have != (uint8_t)((1u << _count) - 1)) return false;
    outLen = 0;
    for (size_t i = 0; i < _count; i++) {
        memcpy(out + outLen, _buf[i], _len[i]);
        outLen += _len[i];
    }
    _active = false;
    return true;
}

void digest(ShaFn sha, const std::vector<uint32_t>& sortedIds, uint8_t out[8]) {
    memset(out, 0, 8);
    if (sortedIds.empty()) return;
    std::vector<uint8_t> buf(sortedIds.size() * 4);
    for (size_t i = 0; i < sortedIds.size(); i++) putU32(buf.data() + 4 * i, sortedIds[i]);
    uint8_t h[32];
    if (sha(buf.data(), buf.size(), h)) memcpy(out, h, 8);
}

size_t encodeIds(const uint8_t owner[kOwnerLen], uint8_t flags, const std::vector<uint32_t>& sortedIds,
                 uint32_t from, size_t maxIds, uint8_t* out, size_t cap, uint32_t& next, bool& last) {
    auto it = std::lower_bound(sortedIds.begin(), sortedIds.end(), from);
    size_t avail = (size_t)(sortedIds.end() - it);
    size_t n = avail < maxIds ? avail : maxIds;
    if (kIdsHdr + 4 * n > cap) return 0;
    last = n == avail;
    uint32_t hi = last ? 0xFFFFFFFFu : it[n - 1];
    memcpy(out, owner, kOwnerLen);
    out[kOwnerLen] = flags;
    putU32(out + kOwnerLen + 1, from);
    putU32(out + kOwnerLen + 5, hi);
    for (size_t i = 0; i < n; i++) putU32(out + kIdsHdr + 4 * i, it[i]);
    next = last ? 0 : hi + 1;
    return kIdsHdr + 4 * n;
}

bool decodeIds(const uint8_t* p, size_t len, IdsChunk& out) {
    if (len < kIdsHdr || (len - kIdsHdr) % 4 != 0) return false;
    out.flags = p[kOwnerLen];
    out.lo = getU32(p + kOwnerLen + 1);
    out.hi = getU32(p + kOwnerLen + 5);
    if (out.hi < out.lo) return false;
    out.ids.clear();
    for (size_t o = kIdsHdr; o < len; o += 4) {
        uint32_t id = getU32(p + o);
        if (id < out.lo || id > out.hi) return false;
        out.ids.push_back(id);
    }
    std::sort(out.ids.begin(), out.ids.end());
    return true;
}

void reconcile(const std::vector<uint32_t>& mineSorted, bool (*tombstoned)(uint32_t, void*), void* ctx,
               const IdsChunk& chunk, std::vector<uint32_t>& toPut, std::vector<uint32_t>& toDel) {
    toPut.clear();
    toDel.clear();
    for (uint32_t id : chunk.ids) {
        if (!std::binary_search(mineSorted.begin(), mineSorted.end(), id) && tombstoned(id, ctx)) {
            toDel.push_back(id);
        }
    }
    for (auto it = std::lower_bound(mineSorted.begin(), mineSorted.end(), chunk.lo);
         it != mineSorted.end() && *it <= chunk.hi; ++it) {
        if (!std::binary_search(chunk.ids.begin(), chunk.ids.end(), *it)) toPut.push_back(*it);
    }
}

void Tombstones::add(uint32_t id) {
    if (has(id)) return;
    _ids[_next] = id;
    _next = (_next + 1) % kCap;
    if (_n < kCap) _n++;
}

bool Tombstones::has(uint32_t id) const {
    for (size_t i = 0; i < _n; i++) {
        if (_ids[i] == id) return true;
    }
    return false;
}

const char* modeName(Mode m) {
    switch (m) {
        case Mode::Lan: return "lan";
        case Mode::Grace: return "grace";
        case Mode::Mesh: return "mesh";
        default: return "off";
    }
}

Mode decide(const FallbackInput& in) {
    if (!in.meshEnabled || !in.peerKnown) return Mode::Off;
    if (in.lanLive && in.lanUsable) return Mode::Lan;
    uint32_t quiet = in.now - (in.lanLastRx ? in.lanLastRx : in.since);
    if (quiet >= kHardQuietMs) return Mode::Mesh;
    if (quiet >= kQuietMs && (!in.lanUsable || !in.listed)) return Mode::Mesh;
    return Mode::Grace;
}

void Pending::put(uint32_t id) {
    if (std::find(_put.begin(), _put.end(), id) != _put.end()) return;
    if (_put.size() >= kMaxPut) { _overflow = true; return; }
    _put.push_back(id);
}

void Pending::del(uint32_t id) {
    forget(id);
    if (std::find(_del.begin(), _del.end(), id) != _del.end()) return;
    if (_del.size() >= kMaxDel) { _overflow = true; return; }
    _del.push_back(id);
}

void Pending::forget(uint32_t id) {
    _put.erase(std::remove(_put.begin(), _put.end(), id), _put.end());
}

void Pending::clear() {
    _put.clear();
    _del.clear();
    _overflow = false;
}

std::vector<uint32_t> Pending::takeDels(size_t max) {
    size_t n = _del.size() < max ? _del.size() : max;
    std::vector<uint32_t> out(_del.begin(), _del.begin() + n);
    _del.erase(_del.begin(), _del.begin() + n);
    return out;
}

bool Pending::takePut(uint32_t& id) {
    if (_put.empty()) return false;
    id = _put.front();
    _put.erase(_put.begin());
    return true;
}

}  // namespace ezmlink
