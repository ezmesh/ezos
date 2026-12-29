// Fuzzes the host-compilable ez.* Lua bindings inside the real Lua 5.4 VM.
//
// The input bytes drive a small interpreter: each step picks one registered
// binding, builds 0-4 arguments of fuzzer-chosen type (nil, boolean, integer,
// float, string, nested table, self-referencing table, or a value returned by
// an earlier call) and calls it under lua_pcall. A Lua error is a normal
// outcome; the fuzzer is looking for memory errors, undefined behaviour,
// hangs and aborts in the C++ glue.
//
// Covered modules: ez.crypto, ez.compression, ez.storage.json_encode/json_decode,
// and the remote-control result serializer (as ez.remote.result_json).
// See tools/fuzz/README.md for what is shimmed and what is left out.

extern "C" {
#include <lua.h>
#include <lualib.h>
#include <lauxlib.h>
}
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#include "lua/bindings/json_codec.h"
#include "remote/lua_result_json.h"

void registerCryptoModule(lua_State* L);
void registerCompressionModule(lua_State* L);

namespace {

// Caps the VM heap so a hostile input cannot make the fuzzer run out of RAM;
// the device has far less memory than the host anyway.
struct Heap { size_t used = 0; static constexpr size_t kLimit = 32u << 20; };

void* limitedAlloc(void* ud, void* ptr, size_t osize, size_t nsize) {
    auto* h = static_cast<Heap*>(ud);
    if (!ptr) osize = 0;
    if (nsize == 0) { free(ptr); h->used -= osize; return nullptr; }
    if (h->used - osize + nsize > Heap::kLimit) return nullptr;
    void* p = realloc(ptr, nsize);
    if (p) h->used += nsize - osize;
    return p;
}

struct Reader {
    const uint8_t* p; size_t n; size_t i = 0;
    bool done() const { return i >= n; }
    uint8_t u8() { return i < n ? p[i++] : 0; }
    uint32_t u32() { uint32_t v = 0; for (int k = 0; k < 4; ++k) v |= (uint32_t)u8() << (8 * k); return v; }
};

constexpr int kPoolSize = 16;

void pushString(lua_State* L, Reader& r) {
    // Low 7 bits: bytes taken from the input. High bit: repeat that chunk 64
    // times, so inputs can reach multi-KB strings without carrying them.
    uint8_t sel = r.u8();
    std::string chunk;
    for (size_t k = 0; k < (size_t)(sel & 0x7F) && !r.done(); ++k) chunk.push_back((char)r.u8());
    std::string s;
    for (int rep = 0; rep < ((sel & 0x80) ? 64 : 1); ++rep) s += chunk;
    lua_pushlstring(L, s.data(), s.size());
}

void pushValue(lua_State* L, Reader& r, int depth);

void pushTable(lua_State* L, Reader& r, int depth) {
    lua_newtable(L);
    int n = r.u8() % 5;
    bool arrayLike = r.u8() & 1;
    for (int k = 0; k < n; ++k) {
        if (arrayLike) lua_pushinteger(L, k + 1);
        else if (r.u8() & 1) lua_pushinteger(L, (int32_t)r.u32());
        else pushString(L, r);
        pushValue(L, r, depth + 1);
        lua_settable(L, -3);
    }
}

void pushValue(lua_State* L, Reader& r, int depth) {
    static const int32_t kInts[] = {0, 1, -1, 2, 15, 16, 17, 255, 256, 1024, 65535,
                                    1 << 20, (1 << 20) + 1, 0x7FFFFFFF, (int32_t)0x80000000};
    switch (r.u8() % 10) {
        case 0: lua_pushnil(L); break;
        case 1: lua_pushboolean(L, r.u8() & 1); break;
        case 2: lua_pushinteger(L, (int32_t)r.u32()); break;
        case 3: lua_pushinteger(L, kInts[r.u8() % (sizeof(kInts) / sizeof(kInts[0]))]); break;
        case 4: { uint32_t bits = r.u32(); float f; memcpy(&f, &bits, 4); lua_pushnumber(L, f); break; }
        case 5: case 6: pushString(L, r); break;
        case 7: {
            // A value returned by an earlier call, so outputs feed inputs
            // (hex_to_bytes -> aes128_ecb_encrypt, base64 round trips, ...).
            lua_getfield(L, LUA_REGISTRYINDEX, "fuzz_pool");
            lua_rawgeti(L, -1, 1 + r.u8() % kPoolSize);
            lua_remove(L, -2);
            break;
        }
        case 8:
            if (depth < 4) pushTable(L, r, depth); else lua_pushnil(L);
            break;
        case 9: {
            // Table that contains itself, as a script could build by accident.
            lua_newtable(L);
            lua_pushvalue(L, -1);
            lua_setfield(L, -2, "self");
            lua_pushinteger(L, 1);
            lua_pushvalue(L, -2);
            lua_settable(L, -3);
            break;
        }
    }
}

struct Fn { std::string name; };

// Collects every function under ez.* into the registry so the driver can pick
// one by index; returns the number found.
std::vector<Fn> collectFunctions(lua_State* L) {
    std::vector<Fn> out;
    lua_newtable(L);  // registry "fuzz_funcs"
    lua_getglobal(L, "ez");
    lua_pushnil(L);
    while (lua_next(L, -2)) {
        if (lua_istable(L, -1)) {
            std::string mod = lua_tostring(L, -2);
            lua_pushnil(L);
            while (lua_next(L, -2)) {
                if (lua_isfunction(L, -1)) {
                    std::string fname = lua_tostring(L, -2);
                    out.push_back({"ez." + mod + "." + fname});
                    lua_pushvalue(L, -1);
                    lua_rawseti(L, -7, (lua_Integer)out.size());
                }
                lua_pop(L, 1);
            }
        }
        lua_pop(L, 1);
    }
    lua_pop(L, 1);  // ez
    lua_setfield(L, LUA_REGISTRYINDEX, "fuzz_funcs");
    return out;
}

// Remote-control LUA_EXEC result serializer: renders its arguments into a
// heap buffer sized from the first argument, so ASan sees any overrun.
int fuzzRemoteJson(lua_State* L) {
    size_t cap = (size_t)(luaL_optinteger(L, 1, 0) & 0x1FFF);
    char* buf = static_cast<char*>(malloc(cap ? cap : 1));
    size_t n = remote_json::serialize(L, 2, lua_gettop(L) - 1, buf, cap);
    if (n > cap) abort();
    lua_pushlstring(L, buf, n);
    free(buf);
    return 1;
}

lua_State* g_L = nullptr;
Heap g_heap;
size_t g_nfuncs = 0;

void init() {
    g_L = lua_newstate(limitedAlloc, &g_heap);
    lua_State* L = g_L;
    // Same standard libraries the scripts rely on, minus io/os/package/debug
    // which are irrelevant here and would give the fuzzer filesystem access.
    luaL_requiref(L, "_G", luaopen_base, 1); lua_pop(L, 1);
    luaL_requiref(L, "string", luaopen_string, 1); lua_pop(L, 1);
    luaL_requiref(L, "table", luaopen_table, 1); lua_pop(L, 1);
    luaL_requiref(L, "math", luaopen_math, 1); lua_pop(L, 1);

    lua_newtable(L);
    lua_setglobal(L, "ez");
    registerCryptoModule(L);
    registerCompressionModule(L);
    // ez.storage.json_* live in storage_bindings.cpp next to filesystem code
    // that cannot be built on the host, so only the JSON entry points are
    // registered here.
    lua_getglobal(L, "ez");
    lua_newtable(L);
    lua_pushcfunction(L, luaJsonEncode); lua_setfield(L, -2, "json_encode");
    lua_pushcfunction(L, luaJsonDecode); lua_setfield(L, -2, "json_decode");
    lua_setfield(L, -2, "storage");
    lua_newtable(L);
    lua_pushcfunction(L, fuzzRemoteJson); lua_setfield(L, -2, "result_json");
    lua_setfield(L, -2, "remote");
    lua_pop(L, 1);

    g_nfuncs = collectFunctions(L).size();
}

}  // namespace

extern "C" int LLVMFuzzerInitialize(int*, char***) {
    init();
    return 0;
}

extern "C" int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size) {
    lua_State* L = g_L;
    Reader r{data, size};

    lua_newtable(L);
    lua_setfield(L, LUA_REGISTRYINDEX, "fuzz_pool");
    int poolNext = 1;

    for (int step = 0; step < 48 && !r.done(); ++step) {
        int top = lua_gettop(L);
        lua_getfield(L, LUA_REGISTRYINDEX, "fuzz_funcs");
        lua_rawgeti(L, -1, 1 + r.u8() % g_nfuncs);
        lua_remove(L, -2);
        int nargs = r.u8() % 5;
        for (int a = 0; a < nargs; ++a) pushValue(L, r, 0);

        if (lua_pcall(L, nargs, LUA_MULTRET, 0) == LUA_OK) {
            // Keep the first results for later steps.
            int nres = lua_gettop(L) - top;
            for (int k = 0; k < nres && k < 2; ++k) {
                lua_getfield(L, LUA_REGISTRYINDEX, "fuzz_pool");
                lua_pushvalue(L, top + 1 + k);
                lua_rawseti(L, -2, poolNext);
                poolNext = poolNext % kPoolSize + 1;
                lua_pop(L, 1);
            }
        }
        lua_settop(L, top);
    }
    lua_gc(L, LUA_GCCOLLECT);
    return 0;
}
