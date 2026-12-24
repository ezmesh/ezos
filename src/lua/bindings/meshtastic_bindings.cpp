// ez.meshtastic module bindings: the Meshtastic wire format from
// src/mesh/meshtastic_wire (pure, host tested) with PSA AES-CTR and the
// radio TX queue attached. Policy (channels, node list, what to show and
// when to send) lives in lua/services/meshtastic.lua.

#include "../lua_bindings.h"
#include "../../hardware/radio.h"
#include "../../mesh/identity.h"
#include "../../mesh/meshcore.h"
#include "../../mesh/meshtastic_wire.h"
#include "../../util/ez_crypto.h"

#include <Crypto.h>  // clean(): wipe that the compiler cannot elide
#include <Curve25519.h>
#include <Preferences.h>
#include <RNG.h>
#include <esp_random.h>

#include <cstdio>
#include <cstdlib>
#include <cstring>

extern Radio* radio;
extern MeshCore* mesh;

// @module ez.meshtastic
// @brief Meshtastic wire format: decode and build LoRa frames
// @description
// Decodes the frames the radio posts on `radio/raw_rx` while the
// Meshtastic profile is active, and builds frames to send. Covers the
// 16-byte radio header, channel keys (including the 1-byte default-key
// indexes) and hashes, AES-CTR, and the Data / User / Position messages.
// PKI direct messages use a Curve25519 key pair of our own, generated
// on first use and kept in NVS (namespace meshcore, key mt_x25519). When
// the identity is passphrase-wrapped (services/identity_lock) the private
// key lives inside the `id_wrap` blob instead: it is fed back in RAM on
// unlock, and while the identity is locked PKI refuses without creating
// a new key. Only the wrap helpers below hand the private key to Lua.
// Node numbers and packet ids are 8-digit lowercase hex strings, because
// Lua integers are 32-bit signed here. Not covered: AEAD channels and
// rebroadcasting. Use services.meshtastic instead of
// calling this module directly.
// @end

namespace {

constexpr size_t kMaxChannels = 8;

mt::Dedup g_dedup;

bool ctr(const uint8_t* key, size_t keyLen, const uint8_t iv[16],
         const uint8_t* in, uint8_t* out, size_t len) {
    return ezcrypto::aesCtr(key, keyLen, iv, in, out, len);
}

void pushHex32(lua_State* L, uint32_t v) {
    char buf[9];
    snprintf(buf, sizeof(buf), "%08x", (unsigned)v);
    lua_pushstring(L, buf);
}

// Parses exactly 8 hex digits (an optional leading "!" is skipped).
bool parseHex32(const char* s, uint32_t& out) {
    if (!s) return false;
    if (*s == '!') s++;
    if (strlen(s) != 8) return false;
    char* end = nullptr;
    unsigned long v = strtoul(s, &end, 16);
    if (!end || *end) return false;
    out = (uint32_t)v;
    return true;
}

struct ChannelSet {
    char names[kMaxChannels][32];
    uint8_t keys[kMaxChannels][32];
    mt::Channel ch[kMaxChannels];
    size_t count = 0;
};

// Reads one channel table { name = string, psk = raw bytes } at stack
// index t. False when the name is empty or too long or the PSK invalid.
bool readChannel(lua_State* L, int t, ChannelSet& set) {
    if (set.count >= kMaxChannels || !lua_istable(L, t)) return false;
    size_t i = set.count;
    lua_getfield(L, t, "name");
    size_t nameLen = 0;
    const char* name = lua_isstring(L, -1) ? lua_tolstring(L, -1, &nameLen) : nullptr;
    bool ok = name && nameLen > 0 && nameLen < sizeof(set.names[i]) && strlen(name) == nameLen;
    if (ok) memcpy(set.names[i], name, nameLen + 1);
    lua_pop(L, 1);
    if (!ok) return false;
    lua_getfield(L, t, "psk");
    size_t pskLen = 0;
    const char* psk = lua_isstring(L, -1) ? lua_tolstring(L, -1, &pskLen) : "";
    bool keyOk = false;
    size_t keyLen = mt::expandPsk(reinterpret_cast<const uint8_t*>(psk), pskLen, set.keys[i], &keyOk);
    lua_pop(L, 1);
    if (!keyOk) return false;
    set.ch[i] = {set.names[i], set.keys[i], keyLen};
    set.count++;
    return true;
}

// ---- Our Curve25519 key pair ----

constexpr const char* kKeyNs = "meshcore";      // wiped with the identity on factory reset
constexpr const char* kKeyName = "mt_x25519";   // NVS keys are <= 15 chars

uint8_t g_priv[32];
uint8_t g_pub[32];
bool g_haveKeys = false;
// True when the RAM key came from the wrapped identity blob (load_key).
// get_privkey_for_wrap refuses to return such a key: the trapdoor that
// keeps a wrapped device from handing its Meshtastic key to the terminal.
bool g_keyFromWrap = false;

bool identityWrapped() { return Identity::hasWrappedBlob(); }

// Locked = wrapped blob present and the identity not unlocked in RAM.
// Without a mesh object we cannot tell, so a wrapped device counts as locked.
bool identityLocked() {
    if (mesh) return mesh->getIdentity().isLocked();
    return identityWrapped();
}

bool loadPlain(uint8_t out[32]) {
    Preferences prefs;
    bool loaded = false;
    if (prefs.begin(kKeyNs, true)) {
        loaded = prefs.getBytesLength(kKeyName) == 32 && prefs.getBytes(kKeyName, out, 32) == 32;
        prefs.end();
    }
    return loaded;
}

bool plainPresent() {
    Preferences prefs;
    bool present = false;
    if (prefs.begin(kKeyNs, true)) {
        present = prefs.isKey(kKeyName);
        prefs.end();
    }
    return present;
}

bool savePlain(const uint8_t key[32]) {
    Preferences prefs;
    if (!prefs.begin(kKeyNs, false)) return false;
    bool saved = prefs.putBytes(kKeyName, key, 32) == 32;
    prefs.end();
    return saved;
}

// Set g_priv/g_pub from a private key. False (and nothing kept) if the
// public key cannot be derived.
bool adopt(const uint8_t priv[32], bool fromWrap) {
    memcpy(g_priv, priv, 32);
    if (!Curve25519::eval(g_pub, g_priv, nullptr)) {
        clean(g_priv, sizeof(g_priv));
        g_haveKeys = false;
        return false;
    }
    g_haveKeys = true;
    g_keyFromWrap = fromWrap;
    return true;
}

// Fresh clamped private key. Mixes the hardware RNG with the RNG the
// identity keys come from.
void generate(uint8_t out[32]) {
    uint8_t mix[32];
    esp_fill_random(out, 32);
    RNG.rand(mix, 32);
    for (int i = 0; i < 32; i++) out[i] ^= mix[i];
    clean(mix, sizeof(mix));
    // X25519 clamping, as Curve25519::dh1 applies it.
    out[0] &= 0xF8;
    out[31] = (out[31] & 0x7F) | 0x40;
}

// Make the key pair available for PKI. Order: key already in RAM; locked
// identity -> refuse; plaintext NVS key (unwrapped devices, and wrapped
// devices from before the key moved into id_wrap); wrapped identity ->
// refuse, since a key generated now would have to be stored in plaintext
// (lua/services/identity_lock adds one to the blob on unlock instead);
// otherwise generate and save one.
bool ensureKeys() {
    if (g_haveKeys) return true;
    if (identityLocked()) return false;
    uint8_t k[32];
    bool ok = false;
    if (loadPlain(k)) {
        ok = adopt(k, false);
    } else if (!identityWrapped()) {
        generate(k);
        ok = savePlain(k) && adopt(k, false);
    }
    clean(k, sizeof(k));
    return ok;
}

// SHA-256 of the X25519 secret shared with `peerPub`: the AES-256-CCM key
// of a PKI direct message in either direction (CryptoEngine::setDHPublicKey
// + hash()). False for a weak or invalid peer key.
bool pkiKey(const uint8_t peerPub[32], uint8_t key[32]) {
    if (!ensureKeys()) return false;
    uint8_t k[32], f[32];
    memcpy(k, peerPub, 32);
    memcpy(f, g_priv, 32);
    bool ok = Curve25519::dh2(k, f);  // rejects weak points
    if (ok) ok = ezcrypto::sha256(k, 32, key);
    clean(k, sizeof(k));
    clean(f, sizeof(f));
    return ok;
}

bool ccm(bool encrypt, const uint8_t key[32], const uint8_t nonce[13],
         const uint8_t* in, size_t len, uint8_t* out, uint8_t tag[8]) {
    return ezcrypto::aesCcm8(encrypt, key, 32, nonce, 13, in, len, out, tag);
}

// Reads a 32-byte public key string at the top of the stack.
bool readKey(lua_State* L, uint8_t out[32]) {
    size_t n = 0;
    const char* s = lua_type(L, -1) == LUA_TSTRING ? lua_tolstring(L, -1, &n) : nullptr;
    if (!s || n != 32) return false;
    memcpy(out, s, 32);
    return true;
}

void setStr(lua_State* L, const char* k, const char* v) {
    lua_pushstring(L, v);
    lua_setfield(L, -2, k);
}

}  // namespace

// @lua ez.meshtastic.presets() -> table
// @brief List the modem presets
// @return Array of { name, bw (kHz), sf, cr (4/cr) }, LongFast first
// @end
LUA_FUNCTION(l_mt_presets) {
    lua_createtable(L, (int)mt::kPresetCount, 0);
    for (size_t i = 0; i < mt::kPresetCount; i++) {
        lua_createtable(L, 0, 4);
        setStr(L, "name", mt::kPresets[i].name);
        lua_pushnumber(L, mt::kPresets[i].bwKhz); lua_setfield(L, -2, "bw");
        lua_pushinteger(L, mt::kPresets[i].sf);   lua_setfield(L, -2, "sf");
        lua_pushinteger(L, mt::kPresets[i].cr);   lua_setfield(L, -2, "cr");
        lua_rawseti(L, -2, (int)i + 1);
    }
    return 1;
}

// @lua ez.meshtastic.regions() -> table
// @brief List the supported Meshtastic regions
// @return Array of { name, start (MHz), stop (MHz) }
// @end
LUA_FUNCTION(l_mt_regions) {
    lua_createtable(L, (int)mt::kRegionCount, 0);
    for (size_t i = 0; i < mt::kRegionCount; i++) {
        lua_createtable(L, 0, 3);
        setStr(L, "name", mt::kRegions[i].name);
        lua_pushnumber(L, mt::kRegions[i].startMhz); lua_setfield(L, -2, "start");
        lua_pushnumber(L, mt::kRegions[i].endMhz);   lua_setfield(L, -2, "stop");
        lua_rawseti(L, -2, (int)i + 1);
    }
    return 1;
}

// @lua ez.meshtastic.frequency(region, preset, channel) -> table
// @brief Frequency slot a Meshtastic node uses for a region, preset and primary channel
// @param region Region name, e.g. "EU_868"
// @param preset Preset name, e.g. "LongFast"
// @param channel Primary channel name; nil or "" for the default channel
// @return { slot (1-based), count, mhz, bw, sf, cr }, or nil for an unknown name or a preset wider than the region
// @example
// local f = ez.meshtastic.frequency("EU_868", "LongFast")  -- f.mhz == 869.525
// @end
LUA_FUNCTION(l_mt_frequency) {
    const mt::Region* region = mt::findRegion(luaL_checkstring(L, 1));
    const mt::Preset* preset = mt::findPreset(luaL_checkstring(L, 2));
    const char* channel = luaL_optstring(L, 3, "");
    mt::Slot slot{};
    if (!region || !preset || !mt::frequencySlot(*region, *preset, channel, slot)) {
        lua_pushnil(L);
        return 1;
    }
    lua_createtable(L, 0, 6);
    lua_pushinteger(L, (lua_Integer)slot.slot);  lua_setfield(L, -2, "slot");
    lua_pushinteger(L, (lua_Integer)slot.count); lua_setfield(L, -2, "count");
    lua_pushnumber(L, slot.mhz);                 lua_setfield(L, -2, "mhz");
    lua_pushnumber(L, preset->bwKhz);            lua_setfield(L, -2, "bw");
    lua_pushinteger(L, preset->sf);              lua_setfield(L, -2, "sf");
    lua_pushinteger(L, preset->cr);              lua_setfield(L, -2, "cr");
    return 1;
}

// @lua ez.meshtastic.channel_info(channel) -> table
// @brief Hash and key class of a channel
// @param channel { name = string, psk = raw key bytes ("\1" = default key) }
// @return { hash (0..255), key_len (0, 16 or 32), public (true for no key or a default-key index) }, or nil if the channel is invalid
// @end
LUA_FUNCTION(l_mt_channel_info) {
    ChannelSet set;
    if (!readChannel(L, 1, set)) {
        lua_pushnil(L);
        return 1;
    }
    const mt::Channel& ch = set.ch[0];
    lua_createtable(L, 0, 3);
    lua_pushinteger(L, mt::channelHash(ch.name, ch.key, ch.keyLen)); lua_setfield(L, -2, "hash");
    lua_pushinteger(L, (lua_Integer)ch.keyLen);                      lua_setfield(L, -2, "key_len");
    lua_pushboolean(L, ch.keyLen == 0 || mt::isPublicKey(ch.key, ch.keyLen));
    lua_setfield(L, -2, "public");
    return 1;
}

// @lua ez.meshtastic.decode(frame, channels, peer_keys) -> table
// @brief Decode one received Meshtastic frame
// @description Parses the header, records the packet for duplicate
// detection, and tries each channel whose hash matches the header. Text,
// node info and position payloads are decoded further. Strings in the
// result are the sender's bytes: sanitise before drawing.
// @param frame Raw frame from `radio/raw_rx`
// @param channels Array of up to 8 { name, psk } tables
// @param peer_keys Optional table: sender node hex -> 32-byte public key, used for a PKI direct message (channel byte 0, addressed to one node)
// @return nil for a frame shorter than the header, else { from, to, id, broadcast, hop_limit, hop_start, hops, want_ack, via_mqtt, channel_hash, next_hop, relay_node, duplicate, pki (channel byte 0 to one node), and when decrypted: channel (index; 0 for PKI), pki_ok (opened with the peer key), port, payload, want_response, request_id, text, user = { id, long_name, short_name, hw_model, role, pki, public_key }, position = { lat, lon, alt } }
// @end
LUA_FUNCTION(l_mt_decode) {
    size_t len = 0;
    const uint8_t* frame = reinterpret_cast<const uint8_t*>(luaL_checklstring(L, 1, &len));
    mt::Header h;
    if (!mt::parseHeader(frame, len, h)) {
        lua_pushnil(L);
        return 1;
    }

    ChannelSet set;
    if (lua_istable(L, 2)) {
        int n = (int)lua_rawlen(L, 2);
        for (int i = 1; i <= n && set.count < kMaxChannels; i++) {
            lua_rawgeti(L, 2, i);
            // Invalid entries still take a slot so the returned index
            // matches the caller's table.
            if (!readChannel(L, lua_gettop(L), set)) {
                set.names[set.count][0] = 0;
                set.ch[set.count] = {nullptr, nullptr, 0};
                set.count++;
            }
            lua_pop(L, 1);
        }
    }

    uint8_t plain[mt::kMaxBody];
    mt::Data data;
    // Upstream tries PKI first for channel byte 0 on a packet to one node,
    // then the channels.
    bool pkiCandidate = h.channel == 0 && h.to != mt::kBroadcast;
    bool pkiOk = false;
    if (pkiCandidate && lua_istable(L, 3)) {
        uint8_t peer[32], key[32];
        char fromHex[9];
        snprintf(fromHex, sizeof(fromHex), "%08x", (unsigned)h.from);
        lua_getfield(L, 3, fromHex);
        bool have = readKey(L, peer);
        lua_pop(L, 1);
        if (have && pkiKey(peer, key)) {
            pkiOk = mt::openPkiFrame(frame, len, h, key, ccm, plain, data);
            clean(key, sizeof(key));
        }
    }
    int idx = pkiOk ? -2 : mt::openFrame(frame, len, h, set.ch, set.count, ctr, plain, data);
    bool opened = idx >= 0 || pkiOk;

    lua_createtable(L, 0, 20);
    pushHex32(L, h.from); lua_setfield(L, -2, "from");
    pushHex32(L, h.to);   lua_setfield(L, -2, "to");
    pushHex32(L, h.id);   lua_setfield(L, -2, "id");
    lua_pushboolean(L, h.to == mt::kBroadcast); lua_setfield(L, -2, "broadcast");
    lua_pushinteger(L, h.hopLimit);  lua_setfield(L, -2, "hop_limit");
    lua_pushinteger(L, h.hopStart);  lua_setfield(L, -2, "hop_start");
    lua_pushboolean(L, h.wantAck);   lua_setfield(L, -2, "want_ack");
    lua_pushboolean(L, h.viaMqtt);   lua_setfield(L, -2, "via_mqtt");
    lua_pushinteger(L, h.channel);   lua_setfield(L, -2, "channel_hash");
    lua_pushinteger(L, h.nextHop);   lua_setfield(L, -2, "next_hop");
    lua_pushinteger(L, h.relayNode); lua_setfield(L, -2, "relay_node");
    lua_pushboolean(L, g_dedup.seen(h.from, h.id)); lua_setfield(L, -2, "duplicate");
    // Channel byte 0 on a packet for one node is how upstream marks a
    // PKI direct message.
    lua_pushboolean(L, pkiCandidate && (pkiOk || idx < 0));
    lua_setfield(L, -2, "pki");

    int hops = mt::hopsAway(h, opened && data.hasBitfield);
    if (hops >= 0) {
        lua_pushinteger(L, hops);
        lua_setfield(L, -2, "hops");
    }
    if (!opened) return 1;

    lua_pushinteger(L, pkiOk ? 0 : idx + 1);  lua_setfield(L, -2, "channel");
    lua_pushboolean(L, pkiOk);                lua_setfield(L, -2, "pki_ok");
    lua_pushinteger(L, (lua_Integer)data.portnum); lua_setfield(L, -2, "port");
    lua_pushlstring(L, reinterpret_cast<const char*>(data.payload), data.payloadLen);
    lua_setfield(L, -2, "payload");
    lua_pushboolean(L, data.wantResponse);    lua_setfield(L, -2, "want_response");
    if (data.requestId) {
        pushHex32(L, data.requestId);
        lua_setfield(L, -2, "request_id");
    }

    if (data.portnum == mt::kPortText) {
        lua_pushlstring(L, reinterpret_cast<const char*>(data.payload), data.payloadLen);
        lua_setfield(L, -2, "text");
    } else if (data.portnum == mt::kPortNodeInfo) {
        mt::User u;
        if (mt::parseUser(data.payload, data.payloadLen, u)) {
            lua_createtable(L, 0, 6);
            setStr(L, "id", u.id);
            setStr(L, "long_name", u.longName);
            setStr(L, "short_name", u.shortName);
            lua_pushinteger(L, (lua_Integer)u.hwModel); lua_setfield(L, -2, "hw_model");
            lua_pushinteger(L, (lua_Integer)u.role);    lua_setfield(L, -2, "role");
            lua_pushboolean(L, u.hasPublicKey);         lua_setfield(L, -2, "pki");
            if (u.hasPublicKey) {
                lua_pushlstring(L, reinterpret_cast<const char*>(u.publicKey), 32);
                lua_setfield(L, -2, "public_key");
            }
            lua_setfield(L, -2, "user");
        }
    } else if (data.portnum == mt::kPortPosition) {
        mt::Position p;
        if (mt::parsePosition(data.payload, data.payloadLen, p) && p.hasLat && p.hasLon) {
            lua_createtable(L, 0, 4);
            lua_pushnumber(L, (lua_Number)(p.latI * 1e-7)); lua_setfield(L, -2, "lat");
            lua_pushnumber(L, (lua_Number)(p.lonI * 1e-7)); lua_setfield(L, -2, "lon");
            if (p.hasAlt) {
                lua_pushinteger(L, p.altM);
                lua_setfield(L, -2, "alt");
            }
            lua_setfield(L, -2, "position");
        }
    }
    return 1;
}

// @lua ez.meshtastic.encode(packet) -> string
// @brief Build an encrypted Meshtastic frame
// @description hop_start is set to hop_limit and the Data bitfield is
// present with ok_to_mqtt clear, so gateways do not publish the packet.
// With `pki_key` (the recipient's 32-byte public key) and a single
// recipient the frame is a PKI direct message: channel byte 0, AES-256-CCM
// under SHA-256 of the X25519 shared secret, as upstream encryptCurve25519().
// @param packet { from = hex, to = hex (default broadcast), id = hex, channel = { name, psk }, port = integer, payload = string, hop_limit = 0..7 (default 3), want_ack = bool, want_response = bool, request_id = hex, pki_key = 32 bytes }
// @return Frame bytes, or nil and an error string
// @example
// local frame = ez.meshtastic.encode({ from = "a1b2c3d4", id = "00000001",
//     channel = { name = "LongFast", psk = "\1" }, port = 1, payload = "hi" })
// @end
LUA_FUNCTION(l_mt_encode) {
    luaL_checktype(L, 1, LUA_TTABLE);
    auto fail = [L](const char* why) {
        lua_pushnil(L);
        lua_pushstring(L, why);
        return 2;
    };
    mt::Header h;
    lua_getfield(L, 1, "from");
    bool ok = parseHex32(lua_tostring(L, -1), h.from);
    lua_pop(L, 1);
    if (!ok || h.from < mt::kNumReserved || h.from == mt::kBroadcast) return fail("bad from");
    lua_getfield(L, 1, "id");
    ok = parseHex32(lua_tostring(L, -1), h.id);
    lua_pop(L, 1);
    if (!ok || h.id == 0) return fail("bad id");
    lua_getfield(L, 1, "to");
    if (!lua_isnil(L, -1) && !parseHex32(lua_tostring(L, -1), h.to)) {
        lua_pop(L, 1);
        return fail("bad to");
    }
    lua_pop(L, 1);
    lua_getfield(L, 1, "hop_limit");
    lua_Integer hop = lua_isnumber(L, -1) ? lua_tointeger(L, -1) : mt::kDefaultHopLimit;
    lua_pop(L, 1);
    if (hop < 0 || hop > 7) return fail("bad hop_limit");
    h.hopLimit = (uint8_t)hop;
    h.hopStart = (uint8_t)hop;
    lua_getfield(L, 1, "want_ack");
    h.wantAck = lua_toboolean(L, -1);
    lua_pop(L, 1);

    uint8_t peer[32];
    lua_getfield(L, 1, "pki_key");
    bool pki = !lua_isnil(L, -1);
    bool keyOk = pki && readKey(L, peer);
    lua_pop(L, 1);
    if (pki && (!keyOk || h.to == mt::kBroadcast)) return fail("bad pki_key");

    ChannelSet set;
    if (!pki) {
        lua_getfield(L, 1, "channel");
        ok = readChannel(L, lua_gettop(L), set);
        lua_pop(L, 1);
        if (!ok) return fail("bad channel");
    }

    mt::Data d;
    lua_getfield(L, 1, "port");
    lua_Integer port = lua_isnumber(L, -1) ? lua_tointeger(L, -1) : 0;
    lua_pop(L, 1);
    if (port <= 0 || port > 511) return fail("bad port");
    d.portnum = (uint32_t)port;
    lua_getfield(L, 1, "want_response");
    d.wantResponse = lua_toboolean(L, -1);
    lua_pop(L, 1);
    lua_getfield(L, 1, "request_id");
    if (!lua_isnil(L, -1) && !parseHex32(lua_tostring(L, -1), d.requestId)) {
        lua_pop(L, 1);
        return fail("bad request_id");
    }
    lua_pop(L, 1);
    d.hasBitfield = true;
    d.bitfield = 0;

    // The payload string stays on the stack (and so alive) until the
    // frame is built.
    lua_getfield(L, 1, "payload");
    size_t payloadLen = 0;
    const char* payload = lua_isstring(L, -1) ? lua_tolstring(L, -1, &payloadLen) : "";
    d.payload = reinterpret_cast<const uint8_t*>(payload);
    d.payloadLen = payloadLen;
    uint8_t out[mt::kMaxFrame];
    size_t n = 0;
    if (pki) {
        uint8_t key[32];
        if (!pkiKey(peer, key)) {
            lua_pop(L, 1);
            return fail("bad pki_key");
        }
        n = mt::sealPkiFrame(h, key, esp_random(), d, ccm, out, sizeof(out));
        clean(key, sizeof(key));
    } else {
        n = mt::sealFrame(h, set.ch[0], d, ctr, out, sizeof(out));
    }
    lua_pop(L, 1);
    if (n == 0) return fail("too long");
    lua_pushlstring(L, reinterpret_cast<const char*>(out), n);
    return 1;
}

// @lua ez.meshtastic.user(info) -> string
// @brief Build a NODEINFO_APP payload (meshtastic.User)
// @param info { id = "!hex", long_name = string (max 40 bytes), short_name = string (max 4 bytes) }
// @return Encoded User message with hw_model PRIVATE_HW and our Curve25519 public key, so peers send PKI direct messages
// @end
LUA_FUNCTION(l_mt_user) {
    luaL_checktype(L, 1, LUA_TTABLE);
    mt::User u;
    auto field = [L](const char* k, char* dst, size_t cap) {
        lua_getfield(L, 1, k);
        const char* s = lua_isstring(L, -1) ? lua_tostring(L, -1) : "";
        snprintf(dst, cap, "%s", s);
        lua_pop(L, 1);
    };
    field("id", u.id, sizeof(u.id));
    field("long_name", u.longName, sizeof(u.longName));
    field("short_name", u.shortName, 5);
    u.hwModel = 255;  // HardwareModel.PRIVATE_HW
    if (ensureKeys()) {
        u.hasPublicKey = true;
        memcpy(u.publicKey, g_pub, 32);
    }
    uint8_t out[160];
    size_t n = mt::buildUser(u, out, sizeof(out));
    lua_pushlstring(L, reinterpret_cast<const char*>(out), n);
    return 1;
}

// @lua ez.meshtastic.public_key() -> string
// @brief Our Meshtastic Curve25519 public key, generated on first use
// @return 32 bytes, or nil if the key could not be created or saved, or the identity is locked
// @end
LUA_FUNCTION(l_mt_public_key) {
    if (!ensureKeys()) {
        lua_pushnil(L);
        return 1;
    }
    lua_pushlstring(L, reinterpret_cast<const char*>(g_pub), 32);
    return 1;
}

// @lua ez.meshtastic.routing_ack() -> string
// @brief Payload of a ROUTING_APP acknowledgement (Routing.error_reason = NONE)
// @return Two bytes; send with port 5 and request_id set to the acknowledged packet id
// @end
LUA_FUNCTION(l_mt_routing_ack) {
    uint8_t out[2];
    size_t n = mt::buildRoutingAck(out, sizeof(out));
    lua_pushlstring(L, reinterpret_cast<const char*>(out), n);
    return 1;
}

// @lua ez.meshtastic.send(frame) -> boolean
// @brief Queue a Meshtastic frame for transmission
// @description Goes through the radio TX queue (listen before talk, duty
// cycle budget). Refused unless the Meshtastic radio profile is active,
// so a Meshtastic frame can never go out on the MeshCore mesh.
// @param frame Frame from ez.meshtastic.encode (17..255 bytes)
// @return true if queued
// @end
LUA_FUNCTION(l_mt_send) {
    size_t len = 0;
    const char* frame = luaL_checklstring(L, 1, &len);
    bool ok = radio && radio->getProfile() == RadioProfile::MESHTASTIC &&
              len > mt::kHeaderLen && len <= mt::kMaxFrame &&
              radio->queueSend(reinterpret_cast<const uint8_t*>(frame), len) == RadioResult::OK;
    lua_pushboolean(L, ok);
    return 1;
}

// @lua ez.meshtastic.reset() -> nil
// @brief Forget the packets recorded for duplicate detection
// @end
LUA_FUNCTION(l_mt_reset) {
    g_dedup.clear();
    return 0;
}

// @lua ez.meshtastic.get_privkey_for_wrap() -> string|nil
// @brief Private key for services.identity_lock to put into the wrapped identity blob
// @description Returns the key in use, the plaintext NVS key, or, on a
// wrapped device that has none, a new key held in RAM only (it becomes
// permanent once identity_lock stores it in id_wrap). Refused while the
// identity is locked and for a key that was loaded from id_wrap, so an
// unlocked wrapped device cannot hand its key to the terminal.
// @return 32 raw bytes, or nil when refused
// @end
LUA_FUNCTION(l_mt_get_privkey_for_wrap) {
    if (identityLocked()) {
        lua_pushnil(L);
        return 1;
    }
    if (!g_haveKeys) {
        uint8_t k[32];
        bool ok;
        if (loadPlain(k)) {
            ok = adopt(k, false);
        } else if (identityWrapped()) {
            generate(k);
            ok = adopt(k, false);
        } else {
            clean(k, sizeof(k));
            ok = ensureKeys();
        }
        clean(k, sizeof(k));
        if (!ok) {
            lua_pushnil(L);
            return 1;
        }
    }
    if (g_keyFromWrap) {
        lua_pushnil(L);
        return 1;
    }
    lua_pushlstring(L, reinterpret_cast<const char*>(g_priv), 32);
    return 1;
}

// @lua ez.meshtastic.load_key(privkey) -> boolean
// @brief Use a private key decrypted from the wrapped identity blob
// @description Called by services.identity_lock after unlock. The key is
// kept in RAM only; get_privkey_for_wrap refuses to return it afterwards.
// @param privkey 32 raw bytes
// @return true if the key was taken; false while locked or for a bad key
// @end
LUA_FUNCTION(l_mt_load_key) {
    size_t n = 0;
    const char* k = luaL_checklstring(L, 1, &n);
    bool ok = n == 32 && !identityLocked() &&
              adopt(reinterpret_cast<const uint8_t*>(k), true);
    lua_pushboolean(L, ok);
    return 1;
}

// @lua ez.meshtastic.delete_plain_key() -> boolean
// @brief Remove the plaintext private key from NVS after it was wrapped
// @description Refused unless the identity is wrapped and unlocked and a
// key is in RAM, so the only copy cannot be deleted by accident.
// @return true if no plaintext key remains
// @end
LUA_FUNCTION(l_mt_delete_plain_key) {
    bool ok = false;
    if (identityWrapped() && !identityLocked() && g_haveKeys) {
        if (!plainPresent()) {
            ok = true;
        } else {
            Preferences prefs;
            if (prefs.begin(kKeyNs, false)) {
                ok = prefs.remove(kKeyName);
                prefs.end();
            }
        }
        if (ok) g_keyFromWrap = true;  // only copy now sits in id_wrap
    }
    lua_pushboolean(L, ok);
    return 1;
}

// @lua ez.meshtastic.write_plain_key(privkey) -> boolean
// @brief Store the private key in plaintext again when the passphrase is removed
// @description Only while the identity is wrapped and unlocked.
// @param privkey 32 raw bytes, as decrypted from the wrapped blob
// @return true if saved and in use
// @end
LUA_FUNCTION(l_mt_write_plain_key) {
    size_t n = 0;
    const char* k = luaL_checklstring(L, 1, &n);
    const uint8_t* key = reinterpret_cast<const uint8_t*>(k);
    bool ok = n == 32 && identityWrapped() && !identityLocked() && savePlain(key) && adopt(key, false);
    lua_pushboolean(L, ok);
    return 1;
}

// @lua ez.meshtastic.has_plain_key() -> boolean
// @brief True when a plaintext Meshtastic private key is stored in NVS
// @end
LUA_FUNCTION(l_mt_has_plain_key) {
    lua_pushboolean(L, plainPresent());
    return 1;
}

static const luaL_Reg meshtastic_funcs[] = {
    {"get_privkey_for_wrap", l_mt_get_privkey_for_wrap},
    {"load_key",         l_mt_load_key},
    {"delete_plain_key", l_mt_delete_plain_key},
    {"write_plain_key",  l_mt_write_plain_key},
    {"has_plain_key",    l_mt_has_plain_key},
    {"presets",      l_mt_presets},
    {"regions",      l_mt_regions},
    {"frequency",    l_mt_frequency},
    {"channel_info", l_mt_channel_info},
    {"decode",       l_mt_decode},
    {"encode",       l_mt_encode},
    {"user",         l_mt_user},
    {"routing_ack",  l_mt_routing_ack},
    {"public_key",   l_mt_public_key},
    {"send",         l_mt_send},
    {"reset",        l_mt_reset},
    {nullptr, nullptr}
};

void registerMeshtasticModule(lua_State* L) {
    lua_register_module(L, "meshtastic", meshtastic_funcs);
}
