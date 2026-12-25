// ez.identity: thin Lua surface over the C++ Identity instance held by
// the global mesh object. The vast majority of the API (sign, verify,
// pubkey accessors, set_node_name) flows through ez.mesh.*; this module
// only exposes the lock / wrap / unwrap operations for issue #118 and
// the history sealing that is keyed off the identity.
//
// Trust model reminder: anything Lua can call, the terminal can call.
// So Lua passes only passphrases: the private keys (MeshCore Ed25519 and
// Meshtastic X25519) are wrapped, unwrapped and written back inside C++
// (src/mesh/identity_wrap.cpp) and no binding returns or accepts them.

#include "../lua_bindings.h"
#include <Crypto.h>  // clean(): wipe that the compiler cannot elide
#include "../../mesh/identity.h"
#include "../../mesh/meshcore.h"
#include "../../mesh/identity_wrap.h"
#include "../../loop_pacer.h"
#include <Arduino.h>
#include <cstring>
#include <esp_random.h>
#include "../../util/history_seal.h"

extern MeshCore* mesh;  // defined in main.cpp

static Identity* getIdentity() {
    if (!mesh) return nullptr;
    return const_cast<Identity*>(&mesh->getIdentity());
}

// @module ez.identity
// @brief Identity-key lock state and wrap/unwrap helpers (issue #118)
// @description
// The user's Ed25519 keypair lives in NVS as the `privkey` / `pubkey`
// pair. Settings -> Security can wrap the private key behind a
// passphrase: PBKDF2-SHA256 (100,000 iterations) derives a 32-byte KEK
// from the passphrase and a random salt; AES-256-GCM seals the 64-byte
// private key plus the 32-byte Meshtastic private key under that KEK,
// with the public key as associated data. The blob lives at NVS key
// `id_wrap`; the plaintext keys are deleted after a successful wrap.
//
// On wrapped boot the C++ Identity sits in `is_locked() == true`
// state -- public key + node name are loaded so the UI can show
// "Unlock <fingerprint>", but signing / mesh init refuse until
// `unlock_with_passphrase()` succeeds. The key bytes never reach Lua;
// every call here takes only passphrases. Each KDF run blocks for about
// a second, so call them from a timer after drawing a busy message.
// @end

// @lua ez.identity.is_locked() -> boolean
// @brief True when the identity is encrypted-at-rest and not yet unlocked
LUA_FUNCTION(l_identity_is_locked) {
    Identity* id = getIdentity();
    lua_pushboolean(L, id && id->isLocked() ? 1 : 0);
    return 1;
}

// @lua ez.identity.is_wrapped() -> boolean
// @brief True when a wrapped-private-key NVS blob exists (whether or
// not the identity is currently unlocked in RAM)
LUA_FUNCTION(l_identity_is_wrapped) {
    lua_pushboolean(L, Identity::hasWrappedBlob() ? 1 : 0);
    return 1;
}

// Return true, or false plus the reason string.
static int pushResult(lua_State* L, bool ok, const char* err) {
    lua_pushboolean(L, ok ? 1 : 0);
    if (ok) return 1;
    lua_pushstring(L, err ? err : "failed");
    return 2;
}

static const uint8_t* argBytes(lua_State* L, int i, size_t* len) {
    return reinterpret_cast<const uint8_t*>(luaL_checklstring(L, i, len));
}

static void boostClock() {
#if defined(ESP_PLATFORM)
    // Keep the PBKDF2 runs at full clock (see ez.crypto.pbkdf2_sha256).
    loop_pacer::boost();
#endif
}

// @lua ez.identity.wrap(passphrase) -> boolean, string|nil
// @brief Encrypt the identity keys at rest under a new passphrase
// @description Seals the Ed25519 private key and the Meshtastic private
// key into `id_wrap`, reads it back and decrypts it, then deletes the
// plaintext keys and any crash dump. A power cut before the plaintext
// delete leaves the device unwrapped on the next boot. The passphrase
// must be at least 6 bytes. Takes about a second.
// @param passphrase New passphrase
// @return true, or false and a reason ("passphrase too short",
// "already wrapped", "device is locked", "self-test failed: ...", ...)
// @end
LUA_FUNCTION(l_identity_wrap) {
    Identity* id = getIdentity();
    size_t len;
    const uint8_t* pw = argBytes(L, 1, &len);
    if (!id) return pushResult(L, false, "no identity");
    boostClock();
    const char* err = nullptr;
    bool ok = id->wrapWithPassphrase(pw, len, meshtasticWrapHooks(), &err);
    return pushResult(L, ok, err);
}

// @lua ez.identity.unlock_with_passphrase(passphrase [, node_name]) -> boolean, string|nil
// @brief Unlock a passphrase-locked identity
// @description Decrypts `id_wrap` and loads the keys into RAM. A blob
// without a Meshtastic key (older format) is re-sealed with one under
// the same passphrase. Does not post `identity/unlocked`; the Lua
// service does that. Takes about a second, two when re-sealing.
// @param passphrase The passphrase
// @param node_name Optional name to apply on top of the persisted one
// @return true, or false and a reason ("auth failed" for a wrong
// passphrase, "not locked", "not wrapped", ...)
// @end
LUA_FUNCTION(l_identity_unlock_with_passphrase) {
    Identity* id = getIdentity();
    size_t len;
    const uint8_t* pw = argBytes(L, 1, &len);
    const char* name = luaL_optstring(L, 2, nullptr);
    if (!id) return pushResult(L, false, "no identity");
    boostClock();
    const char* err = nullptr;
    bool ok = id->unlockWithPassphrase(pw, len, name, meshtasticWrapHooks(), &err);
    return pushResult(L, ok, err);
}

// @lua ez.identity.unwrap(passphrase) -> boolean, string|nil
// @brief Remove the passphrase: store the identity keys in plaintext again
// @description Only while unlocked. Checks the passphrase against
// `id_wrap`, writes the Meshtastic and then the Ed25519 private key back
// to NVS, and deletes `id_wrap`.
// @param passphrase The current passphrase
// @return true, or false and a reason ("unlock first", "auth failed", ...)
// @end
LUA_FUNCTION(l_identity_unwrap) {
    Identity* id = getIdentity();
    size_t len;
    const uint8_t* pw = argBytes(L, 1, &len);
    if (!id) return pushResult(L, false, "no identity");
    boostClock();
    const char* err = nullptr;
    bool ok = id->unwrapWithPassphrase(pw, len, meshtasticWrapHooks(), &err);
    return pushResult(L, ok, err);
}

// @lua ez.identity.change_passphrase(old, new) -> boolean, string|nil
// @brief Re-seal the wrapped identity under a new passphrase
// @description Writes the new blob and decrypts it from NVS; on a
// mismatch the old blob is put back. The new passphrase must be at
// least 6 bytes. Takes about two seconds.
// @param old Current passphrase
// @param new New passphrase
// @return true, or false and a reason
// @end
LUA_FUNCTION(l_identity_change_passphrase) {
    Identity* id = getIdentity();
    size_t oldLen, newLen;
    const uint8_t* oldPw = argBytes(L, 1, &oldLen);
    const uint8_t* newPw = argBytes(L, 2, &newLen);
    if (!id) return pushResult(L, false, "no identity");
    boostClock();
    const char* err = nullptr;
    bool ok = id->changePassphrase(oldPw, oldLen, newPw, newLen, meshtasticWrapHooks(), &err);
    return pushResult(L, ok, err);
}

// @lua ez.identity.wrap_info() -> table|nil
// @brief Header fields of the wrapped blob, nil when not wrapped
// @description For diagnostics; reads no key material.
// @return { version = 1|2, iterations = n, bytes = blob length }, or nil
// (also nil for an unreadable blob)
// @end
LUA_FUNCTION(l_identity_wrap_info) {
    uint8_t buf[idwrap::kMaxBlob];
    size_t len = 0;
    idwrap::Parsed p;
    if (!Identity::readWrappedBlob(buf, &len, sizeof(buf)) || idwrap::parse(buf, len, &p)) {
        lua_pushnil(L);
        return 1;
    }
    lua_createtable(L, 0, 3);
    lua_pushinteger(L, p.version);
    lua_setfield(L, -2, "version");
    lua_pushinteger(L, (lua_Integer)p.iters);
    lua_setfield(L, -2, "iterations");
    lua_pushinteger(L, (lua_Integer)len);
    lua_setfield(L, -2, "bytes");
    return 1;
}

// ---------------------------------------------------------------------------
// Message-history sealing. The key is derived from the identity private
// key inside C++ (Identity::deriveKey) and wiped after each call, so Lua
// only ever sees sealed blobs and plaintext it already had.
// ---------------------------------------------------------------------------

// Largest plaintext / blob accepted, well above the biggest history file
// (1000 channel messages of JSON).
static constexpr size_t kHistoryMaxBytes = 1024 * 1024;

static void* historyAlloc(size_t n) {
    void* p = ps_malloc(n ? n : 1);
    return p ? p : malloc(n ? n : 1);
}

static void historyWipe(void* p, size_t n) {
    if (p && n) clean(p, n);
}

static bool historyKey(uint8_t key[ezhist::kKeyLen]) {
    Identity* id = getIdentity();
    return id && id->deriveKey(ezhist::kHistoryKeyInfo, key);
}

// @lua ez.identity.history_available() -> boolean
// @brief True when the message-history key can be derived
// @description False while the identity is passphrase-locked (issue
// #118) or has no keypair; history must not be loaded or saved then.
LUA_FUNCTION(l_identity_history_available) {
    uint8_t key[ezhist::kKeyLen];
    bool ok = historyKey(key);
    clean(key, sizeof(key));
    lua_pushboolean(L, ok ? 1 : 0);
    return 1;
}

// @lua ez.identity.history_seal(name, plaintext) -> string | nil
// @brief Seal a history file with the identity-derived history key
// @description Returns an "EZH1" blob: magic, version, 12-byte random
// nonce, AES-256-GCM ciphertext and tag, with the store name bound in
// as AAD. The key is HKDF-SHA256 of the identity private key with info
// "ezos-history-v1". Returns nil while locked or on bad input.
// @param name Logical store name, 1..64 bytes (e.g. "dm", "ch/#test")
// @param plaintext Bytes to seal, at most 1 MiB
// @return Sealed blob, or nil
// @example
// local blob = ez.identity.history_seal("dm", json)
// @end
LUA_FUNCTION(l_identity_history_seal) {
    size_t nameLen, ptLen;
    const char* name = luaL_checklstring(L, 1, &nameLen);
    const char* pt = luaL_checklstring(L, 2, &ptLen);
    if (nameLen == 0 || nameLen > ezhist::kMaxNameLen || ptLen > kHistoryMaxBytes) {
        lua_pushnil(L);
        return 1;
    }
    uint8_t key[ezhist::kKeyLen];
    if (!historyKey(key)) {
        clean(key, sizeof(key));
        lua_pushnil(L);
        return 1;
    }
    uint8_t nonce[ezhist::kNonceLen];
    esp_fill_random(nonce, sizeof(nonce));
    size_t outLen = ptLen + ezhist::kOverhead;
    uint8_t* out = static_cast<uint8_t*>(historyAlloc(outLen));
    bool ok = out && ezhist::seal(key, name, nameLen, nonce,
                                  reinterpret_cast<const uint8_t*>(pt), ptLen, out);
    clean(key, sizeof(key));
    if (ok) lua_pushlstring(L, reinterpret_cast<char*>(out), outLen);
    else lua_pushnil(L);
    free(out);
    return 1;
}

// @lua ez.identity.history_open(name, blob) -> string | nil, string
// @brief Open an "EZH1" history blob sealed by history_seal
// @description Verifies magic, version and the GCM tag (which covers
// the store name). On failure returns nil plus a reason: "locked",
// "too short", "bad magic", "unsupported version", "bad name" or
// "authentication failed" (tampered, wrong store name or other identity).
// @param name Store name the blob was sealed under
// @param blob Sealed bytes
// @return Plaintext, or nil and an error string
LUA_FUNCTION(l_identity_history_open) {
    size_t nameLen, blobLen;
    const char* name = luaL_checklstring(L, 1, &nameLen);
    const char* blob = luaL_checklstring(L, 2, &blobLen);
    if (blobLen > kHistoryMaxBytes + ezhist::kOverhead) {
        lua_pushnil(L);
        lua_pushstring(L, "too large");
        return 2;
    }
    uint8_t key[ezhist::kKeyLen];
    if (!historyKey(key)) {
        clean(key, sizeof(key));
        lua_pushnil(L);
        lua_pushstring(L, "locked");
        return 2;
    }
    size_t cap = blobLen > ezhist::kOverhead ? blobLen - ezhist::kOverhead : 0;
    uint8_t* out = static_cast<uint8_t*>(historyAlloc(cap));
    if (!out) {
        clean(key, sizeof(key));
        lua_pushnil(L);
        lua_pushstring(L, "out of memory");
        return 2;
    }
    size_t outLen = 0;
    ezhist::OpenResult r = ezhist::open(key, name, nameLen,
                                        reinterpret_cast<const uint8_t*>(blob), blobLen,
                                        out, &outLen);
    clean(key, sizeof(key));
    if (r == ezhist::OpenResult::Ok) {
        lua_pushlstring(L, reinterpret_cast<char*>(out), outLen);
        historyWipe(out, cap);
        free(out);
        return 1;
    }
    historyWipe(out, cap);
    free(out);
    lua_pushnil(L);
    lua_pushstring(L, ezhist::resultName(r));
    return 2;
}

static const luaL_Reg identity_funcs[] = {
    {"history_available",    l_identity_history_available},
    {"history_seal",         l_identity_history_seal},
    {"history_open",         l_identity_history_open},
    {"is_locked",            l_identity_is_locked},
    {"is_wrapped",           l_identity_is_wrapped},
    {"wrap_info",            l_identity_wrap_info},
    {"wrap",                 l_identity_wrap},
    {"unlock_with_passphrase", l_identity_unlock_with_passphrase},
    {"unwrap",               l_identity_unwrap},
    {"change_passphrase",    l_identity_change_passphrase},
    {nullptr, nullptr},
};

void registerIdentityModule(lua_State* L) {
    lua_register_module(L, "identity", identity_funcs);
    Serial.println("[LuaRuntime] Registered ez.identity");
}
