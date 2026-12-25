// Runner for the host binding tests.
//
// Builds a Lua VM the way the firmware does (LuaRuntime owns the main state,
// modules register under the global `ez`), registers the binding files that
// build on the host, and runs one test script. Each test case runs in its
// own forked child, so the bindings' static state (timer pool, bus
// subscriptions, fake NVS) starts clean for every case and a crash or a
// sanitizer report fails only that case.
//
// Usage: bindtest [--no-fork] [--filter <text>] <lib/t.lua> <test.lua>
//   --no-fork   run the cases in this process (for a debugger); state then
//               leaks from one case to the next
//   --filter    run only cases whose name contains <text>
//
// The scripts get a global `host` table next to `ez`; see README.md.

extern "C" {
#include <lua.h>
#include <lualib.h>
#include <lauxlib.h>
}
#include <Arduino.h>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>
#include <sys/wait.h>
#include <unistd.h>

#include "host_nvs.h"
#include "loop_pacer.h"
#include "lua/lua_runtime.h"
#include "lua/lua_protect.h"
#include "lua/bindings/bus_bindings.h"
#include "lua/bindings/json_codec.h"
#include "lua/bindings/mesh_codec_bindings.h"
#include "lua/bindings/spam_bindings.h"
#include "lua/bindings/prefs_bindings.h"
#include "lua/bindings/timer_bindings.h"
#include "util/log.h"
#include "remote/lua_result_json.h"

void registerCompanionModule(lua_State* L);
void registerCompressionModule(lua_State* L);
void registerCryptoModule(lua_State* L);

// ---------------------------------------------------------------------------
// Firmware symbols the bindings link against
// ---------------------------------------------------------------------------

namespace {
std::vector<std::string> g_logs;   // everything LOG() and Serial printed
uint32_t g_workNoted = 0;          // loop_pacer::noteWork() calls
bool g_ticking = false;            // inside host.tick() / host.advance()

void captureSerial(const char* text) { g_logs.emplace_back(text); }
}  // namespace

// LOG() prints through Serial (captured above) and then calls this to feed
// the on-device ring buffer; one copy of each line is enough here.
void log_buffer_appendf(const char*, const char*, ...) {}
void serial_lock() {}
void serial_unlock() {}

namespace loop_pacer {
void noteWork() { ++g_workNoted; }
}  // namespace loop_pacer

// The bindings reach the main state through LUA_STATE, which is
// LuaRuntime::instance().getState(). Only the members they use exist here.
LuaRuntime& LuaRuntime::instance() {
    static LuaRuntime runtime;
    return runtime;
}
LuaRuntime::~LuaRuntime() {}
// Allocator with an optional ceiling so tests can make Lua run out of
// memory (host.mem_limit). Mirrors luaL_newstate's default otherwise.
namespace {
size_t g_memUsed = 0;
size_t g_memLimit = 0;  // 0 = unlimited

void* limitedAlloc(void*, void* ptr, size_t osize, size_t nsize) {
    size_t old = ptr ? osize : 0;
    if (nsize == 0) {
        free(ptr);
        g_memUsed -= old;
        return nullptr;
    }
    if (g_memLimit && nsize > old && g_memUsed - old + nsize > g_memLimit) return nullptr;
    void* p = realloc(ptr, nsize);
    if (p) g_memUsed = g_memUsed - old + nsize;
    return p;
}

int panicHandler(lua_State* L) {
    fprintf(stderr, "PANIC: unprotected error in call to Lua API (%s)\n", lua_tostring(L, -1));
    return 0;  // Lua aborts after this returns
}
}  // namespace

bool LuaRuntime::init() {
    _state = lua_newstate(limitedAlloc, nullptr);
    if (_state) lua_atpanic(_state, panicHandler);
    return _state != nullptr;
}

// ---------------------------------------------------------------------------
// host.* : what a test script uses to play the hardware's part
// ---------------------------------------------------------------------------

namespace {

// One pass of the firmware's LuaRuntime::update(): timers and deferred
// coroutines first, then queued bus messages.
void tickOnce(lua_State* L) {
    processLuaTimers();
    MessageBus::instance().process(L);
}

int hostNow(lua_State* L) {
    // Lua integers are 32-bit signed here; ez.system.millis() does the same.
    lua_pushinteger(L, (lua_Integer)millis());
    return 1;
}

int hostSetMillis(lua_State* L) {
    host::clockMs = (uint32_t)luaL_checknumber(L, 1);
    return 0;
}

int hostTick(lua_State* L) {
    if (g_ticking) return luaL_error(L, "host.tick() called from inside a timer or bus callback");
    g_ticking = true;
    tickOnce(L);
    g_ticking = false;
    return 0;
}

int hostAdvance(lua_State* L) {
    lua_Integer ms = luaL_checkinteger(L, 1);
    lua_Integer step = luaL_optinteger(L, 2, 1);
    if (ms < 0 || step < 1) return luaL_error(L, "host.advance(ms, step): ms >= 0, step >= 1");
    if (g_ticking) return luaL_error(L, "host.advance() called from inside a timer or bus callback");
    g_ticking = true;
    while (ms > 0) {
        lua_Integer d = ms < step ? ms : step;
        host::clockMs += (uint32_t)d;
        ms -= d;
        tickOnce(L);
    }
    g_ticking = false;
    return 0;
}

int hostDueIn(lua_State* L) {
    uint32_t ms = luaTimersMsUntilDue();
    if (ms == UINT32_MAX) lua_pushnil(L); else lua_pushinteger(L, (lua_Integer)ms);
    return 1;
}

int hostTakeWork(lua_State* L) {
    lua_pushinteger(L, (lua_Integer)g_workNoted);
    g_workNoted = 0;
    return 1;
}

int hostLogs(lua_State* L) {
    lua_createtable(L, (int)g_logs.size(), 0);
    for (size_t i = 0; i < g_logs.size(); ++i) {
        lua_pushlstring(L, g_logs[i].data(), g_logs[i].size());
        lua_rawseti(L, -2, (lua_Integer)i + 1);
    }
    g_logs.clear();
    return 1;
}

const char* const kNvsTypes[] = {"int8", "uint8", "int16", "uint16", "int32", "uint32",
                                 "int64", "uint64", "string", "blob", nullptr};

int hostNvsSeed(lua_State* L) {
    const char* key = luaL_checkstring(L, 1);
    int type = luaL_checkoption(L, 2, nullptr, kNvsTypes);
    static const size_t kWidth[] = {1, 1, 2, 2, 4, 4, 8, 8};
    bool ok;
    if (type <= host_nvs::U64) {
        // Two's complement little-endian, cut to the entry's width.
        int64_t v = (int64_t)luaL_checknumber(L, 3);
        ok = host_nvs::set(key, (host_nvs::Type)type, &v, kWidth[type]);
    } else {
        size_t n = 0;
        const char* s = luaL_checklstring(L, 3, &n);
        ok = host_nvs::set(key, (host_nvs::Type)type, s, n);
    }
    lua_pushboolean(L, ok);
    return 1;
}

int hostNvsType(lua_State* L) {
    auto& entries = host_nvs::store().entries;
    auto it = entries.find(luaL_checkstring(L, 1));
    if (it == entries.end()) lua_pushnil(L); else lua_pushstring(L, kNvsTypes[it->second.type]);
    return 1;
}

int hostNvsFailWrites(lua_State* L) {
    host_nvs::store().failWrites = lua_toboolean(L, 1);
    return 0;
}

int hostBusPost(lua_State* L) {
    MessageBus::instance().post(luaL_checkstring(L, 1), luaL_optstring(L, 2, nullptr));
    return 0;
}

int hostBusPostTable(lua_State* L) {
    lua_Integer value = luaL_checkinteger(L, 2);
    MessageBus::instance().postTable(luaL_checkstring(L, 1), [value](lua_State* S) {
        lua_createtable(S, 0, 1);
        lua_pushinteger(S, value);
        lua_setfield(S, -2, "value");
    });
    return 0;
}

// host.mem_limit(extra_bytes | nil): cap Lua's heap at what it uses now
// plus extra_bytes; nil removes the cap.
int hostMemLimit(lua_State* L) {
    if (lua_isnoneornil(L, 1)) {
        g_memLimit = 0;
    } else {
        lua_gc(L, LUA_GCCOLLECT);
        g_memLimit = g_memUsed + (size_t)luaL_checkinteger(L, 1);
    }
    return 0;
}

// host.deliver(co, nbytes): hand a suspended coroutine an nbytes string
// the way AsyncIO::processResults and the ez.http response path do
// (lua_protect::call on the main state, then moveTo, or nil, "out of
// memory"), resume it, and return what the coroutine returned.
int hostDeliver(lua_State* L) {
    lua_State* co = lua_tothread(L, 1);
    luaL_argcheck(L, co != nullptr, 1, "coroutine expected");
    size_t n = (size_t)luaL_checkinteger(L, 2);
    std::string data(n, 'x');
    lua_State* M = LUA_STATE;
    auto push = [&](lua_State* S) { lua_pushlstring(S, data.data(), data.size()); };
    int nargs = 0;
    if (lua_protect::call(M, push, 1) == LUA_OK) {
        if (lua_protect::moveTo(M, co, 1)) {
            nargs = 1;
        } else {
            lua_pop(M, 1);
            nargs = lua_protect::pushOutOfMemory(M, co);
        }
    } else {
        lua_pop(M, 1);
        nargs = lua_protect::pushOutOfMemory(M, co);
    }
    g_memLimit = 0;  // let the coroutine and the test run freely again
    int nres = 0;
    int status = lua_resume(co, L, nargs, &nres);
    if (status != LUA_OK && status != LUA_YIELD) return lua_error(L);
    lua_xmove(co, L, nres);
    return nres;
}

// host.remote_json(cap, ...) -> string: renders the values after `cap`
// with the remote-control LUA_EXEC serializer into a heap buffer of exactly
// `cap` bytes, so ASan catches any write past the end.
int hostRemoteJson(lua_State* L) {
    lua_Integer cap = luaL_checkinteger(L, 1);
    luaL_argcheck(L, cap >= 0 && cap <= (1 << 20), 1, "cap out of range");
    char* buf = static_cast<char*>(malloc(cap ? (size_t)cap : 1));
    size_t n = remote_json::serialize(L, 2, lua_gettop(L) - 1, buf, (size_t)cap);
    lua_pushlstring(L, buf, n);
    free(buf);
    return 1;
}

const luaL_Reg kHostFuncs[] = {
    {"mem_limit", hostMemLimit},
    {"deliver", hostDeliver},
    {"remote_json", hostRemoteJson},
    {"now", hostNow},
    {"set_millis", hostSetMillis},
    {"tick", hostTick},
    {"advance", hostAdvance},
    {"due_in", hostDueIn},
    {"take_work", hostTakeWork},
    {"logs", hostLogs},
    {"nvs_seed", hostNvsSeed},
    {"nvs_type", hostNvsType},
    {"nvs_fail_writes", hostNvsFailWrites},
    {"bus_post", hostBusPost},
    {"bus_post_table", hostBusPostTable},
    {nullptr, nullptr}
};

lua_State* createVm() {
    host::serialSink = captureSerial;
    if (!LuaRuntime::instance().init()) return nullptr;
    lua_State* L = LUA_STATE;
    // io, os, package and debug are not built (tools/host/lua_vm.mk).
    luaL_requiref(L, "_G", luaopen_base, 1); lua_pop(L, 1);
    luaL_requiref(L, "coroutine", luaopen_coroutine, 1); lua_pop(L, 1);
    luaL_requiref(L, "string", luaopen_string, 1); lua_pop(L, 1);
    luaL_requiref(L, "table", luaopen_table, 1); lua_pop(L, 1);
    luaL_requiref(L, "math", luaopen_math, 1); lua_pop(L, 1);
    luaL_requiref(L, "utf8", luaopen_utf8, 1); lua_pop(L, 1);

    lua_newtable(L);
    lua_setglobal(L, "ez");

    // system_bindings.cpp, storage_bindings.cpp and mesh_bindings.cpp need
    // hardware and are not built; their host-buildable parts add themselves
    // to these empty module tables the same way they do on the device.
    lua_getglobal(L, "ez");
    lua_newtable(L); lua_setfield(L, -2, "system");
    lua_newtable(L);
    lua_pushcfunction(L, luaJsonEncode); lua_setfield(L, -2, "json_encode");
    lua_pushcfunction(L, luaJsonDecode); lua_setfield(L, -2, "json_decode");
    lua_setfield(L, -2, "storage");
    lua_newtable(L); lua_setfield(L, -2, "mesh");
    lua_pop(L, 1);

    registerTimerFunctions(L);
    registerPrefsFunctions(L);
    registerMeshCodecFunctions(L);
    registerSpamFunctions(L);
    registerBusModule(L);
    registerCompanionModule(L);
    registerCryptoModule(L);
    registerCompressionModule(L);

    luaL_newlib(L, kHostFuncs);
    lua_setglobal(L, "host");
    g_logs.clear();
    return L;
}

int traceback(lua_State* L) {
    luaL_traceback(L, L, lua_tostring(L, 1), 1);
    return 1;
}

bool runFile(lua_State* L, const char* path) {
    lua_pushcfunction(L, traceback);
    if (luaL_loadfile(L, path) != LUA_OK || lua_pcall(L, 0, 0, -2) != LUA_OK) {
        fprintf(stderr, "%s\n", lua_tostring(L, -1));
        return false;
    }
    lua_pop(L, 1);
    return true;
}

// Runs case `index` of the table t.cases and prints its result line, with
// the error underneath when it fails.
bool runCase(lua_State* L, int index, const char* name) {
    lua_pushcfunction(L, traceback);
    lua_getglobal(L, "t");
    lua_getfield(L, -1, "run_case");
    lua_remove(L, -2);
    lua_pushinteger(L, index);
    bool ok = lua_pcall(L, 1, 0, -3) == LUA_OK;
    printf("%s %s\n", ok ? "ok  " : "FAIL", name);
    if (!ok) {
        // Indent the message and traceback under the case's line.
        std::string msg = lua_tostring(L, -1);
        size_t pos = 0;
        while ((pos = msg.find('\n', pos)) != std::string::npos) msg.replace(pos++, 1, "\n    ");
        printf("    %s\n", msg.c_str());
        lua_pop(L, 1);
    }
    lua_pop(L, 1);
    return ok;
}

}  // namespace

int main(int argc, char** argv) {
    bool useFork = true;
    const char* filter = nullptr;
    std::vector<const char*> files;
    for (int i = 1; i < argc; ++i) {
        if (!strcmp(argv[i], "--no-fork")) useFork = false;
        else if (!strcmp(argv[i], "--filter") && i + 1 < argc) filter = argv[++i];
        else files.push_back(argv[i]);
    }
    if (files.size() != 2) {
        fprintf(stderr, "usage: %s [--no-fork] [--filter <text>] <lib/t.lua> <test.lua>\n", argv[0]);
        return 2;
    }

    lua_State* L = createVm();
    if (!L || !runFile(L, files[0]) || !runFile(L, files[1])) return 2;

    lua_getglobal(L, "t");
    lua_getfield(L, -1, "cases");
    int count = (int)lua_rawlen(L, -1);
    std::vector<std::string> names;
    for (int i = 1; i <= count; ++i) {
        lua_rawgeti(L, -1, i);
        lua_getfield(L, -1, "name");
        names.emplace_back(lua_tostring(L, -1));
        lua_pop(L, 2);
    }
    lua_pop(L, 2);

    printf("# %s\n", files[1]);
    int failed = 0, ran = 0;
    for (int i = 1; i <= count; ++i) {
        const std::string& name = names[i - 1];
        if (filter && name.find(filter) == std::string::npos) continue;
        ++ran;
        bool ok;
        fflush(stdout);
        if (!useFork) {
            ok = runCase(L, i, name.c_str());
        } else {
            pid_t pid = fork();
            if (pid < 0) { perror("fork"); return 2; }
            if (pid == 0) {
                alarm(30);  // a case that hangs is killed and reported
                bool pass = runCase(L, i, name.c_str());
                fflush(stdout);
                // exit(), not _exit(): the coverage counters are written at exit.
                exit(pass ? 0 : 1);
            }
            int status = 0;
            waitpid(pid, &status, 0);
            ok = WIFEXITED(status) && WEXITSTATUS(status) == 0;
            // The child prints its own result line unless it died first
            // (signal, sanitizer abort, timeout).
            if (WIFSIGNALED(status)) {
                printf("FAIL %s\n    killed by signal %d\n", name.c_str(), WTERMSIG(status));
            } else if (WIFEXITED(status) && WEXITSTATUS(status) > 1) {
                printf("FAIL %s\n    exited with status %d (see the report above)\n", name.c_str(),
                       WEXITSTATUS(status));
            }
        }
        if (!ok) ++failed;
    }
    printf("# %d cases, %d failed\n", ran, failed);
    if (ran == 0) { fprintf(stderr, "no test cases ran\n"); return 2; }
    return failed ? 1 : 0;
}
