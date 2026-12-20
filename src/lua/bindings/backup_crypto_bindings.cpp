#include "../lua_bindings.h"
#include "../../util/backup_crypto/monocypher.h"
extern "C" {
#include "../../util/backup_crypto/tweetnacl.h"
}
#include <esp_heap_caps.h>
#include <esp_random.h>
#include <cstring>

extern "C" void randombytes(unsigned char* out, unsigned long long n) {
    esp_fill_random(out, static_cast<size_t>(n));
}

static int fail(lua_State* L, const char* message) {
    lua_pushnil(L); lua_pushstring(L, message); return 2;
}

// @lua ez.crypto.argon2id(passphrase, salt, memory_kib, passes) -> string | nil, error
// @brief Derive a 32-byte backup key with Argon2id v19, one lane.
// @param passphrase 1..256 bytes; never persisted by this binding.
// @param salt Exactly 16 bytes.
// @param memory_kib 1024 (fixed v1 device profile, allocated in PSRAM).
// @param passes 3 (fixed v1 device profile).
// @description Rejects other costs before allocation. Returns nil on insufficient PSRAM.
static int argon(lua_State* L) {
    size_t pn, sn;
    auto pass = reinterpret_cast<const uint8_t*>(luaL_checklstring(L, 1, &pn));
    auto salt = reinterpret_cast<const uint8_t*>(luaL_checklstring(L, 2, &sn));
    if (!pn || pn > 256 || sn != 16 || luaL_checkinteger(L,3) != 1024 ||
        luaL_checkinteger(L,4) != 3) return fail(L, "invalid Argon2id parameters");
    void* work = heap_caps_malloc(1024 * 1024, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    if (!work) return fail(L, "insufficient PSRAM for backup key");
    uint8_t key[32];
    crypto_argon2_config cfg = {CRYPTO_ARGON2_ID, 1024, 3, 1};
    crypto_argon2_inputs in = {pass, salt, static_cast<uint32_t>(pn), 16};
    crypto_argon2(key, 32, work, cfg, in, crypto_argon2_no_extras);
    crypto_wipe(work, 1024 * 1024); free(work);
    lua_pushlstring(L, reinterpret_cast<char*>(key), 32);
    crypto_wipe(key, 32);
    return 1;
}

static int box(lua_State* L, bool open) {
    size_t kn, nn, dn;
    auto key = reinterpret_cast<const uint8_t*>(luaL_checklstring(L,1,&kn));
    auto nonce = reinterpret_cast<const uint8_t*>(luaL_checklstring(L,2,&nn));
    auto data = reinterpret_cast<const uint8_t*>(luaL_checklstring(L,3,&dn));
    if (kn != 32 || nn != 24 || dn > 600 * 1024 || (open && dn < 16))
        return fail(L, "invalid secretbox parameters");
    size_t pad = open ? 16 : 32, n = dn + pad;
    auto in = static_cast<uint8_t*>(heap_caps_calloc(1,n,MALLOC_CAP_SPIRAM|MALLOC_CAP_8BIT));
    auto out = static_cast<uint8_t*>(heap_caps_malloc(n,MALLOC_CAP_SPIRAM|MALLOC_CAP_8BIT));
    if (!in || !out) { free(in); free(out); return fail(L,"insufficient PSRAM"); }
    memcpy(in+pad,data,dn);
    int rc = open ? crypto_secretbox_open(out,in,n,nonce,key) : crypto_secretbox(out,in,n,nonce,key);
    if (!rc) lua_pushlstring(L,reinterpret_cast<char*>(out)+(open?32:16),n-(open?32:16));
    crypto_wipe(in,n); crypto_wipe(out,n); free(in); free(out);
    return rc ? fail(L,"wrong passphrase or damaged backup") : 1;
}
// @lua ez.crypto.secretbox_seal(key, nonce, plaintext) -> string | nil, error
// @brief XSalsa20-Poly1305 encryption; output is 16-byte tag followed by ciphertext.
// @param key Exactly 32 bytes.
// @param nonce Exactly 24 fresh random bytes per encryption with this key.
// @param plaintext At most 600 KiB.
static int seal(lua_State* L) { return box(L,false); }
// @lua ez.crypto.secretbox_open(key, nonce, ciphertext) -> string | nil, error
// @brief Authenticate then decrypt a tag-prefixed XSalsa20-Poly1305 backup payload.
// @description Returns nil on authentication failure; never returns unauthenticated plaintext.
static int openbox(lua_State* L) { return box(L,true); }

void registerBackupCrypto(lua_State* L) {
    lua_getglobal(L,"ez"); lua_getfield(L,-1,"crypto");
    lua_pushcfunction(L,argon); lua_setfield(L,-2,"argon2id");
    lua_pushcfunction(L,seal); lua_setfield(L,-2,"secretbox_seal");
    lua_pushcfunction(L,openbox); lua_setfield(L,-2,"secretbox_open");
    lua_pop(L,2);
}
