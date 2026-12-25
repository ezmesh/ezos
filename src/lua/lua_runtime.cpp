#include "lua_runtime.h"
#include "async.h"
#include "embedded_scripts.h"
#include "../config.h"
#include "../util/log.h"
#include "../hardware/sd_manager.h"
#include <esp_heap_caps.h>
#include <LittleFS.h>
#include <SD.h>
#include <string>

// Include Lua headers
extern "C" {
#include <lua.h>
#include <lualib.h>
#include <lauxlib.h>
}

// Forward declarations of module registration functions
void registerSystemModule(lua_State* L);
void registerDisplayModule(lua_State* L);
void registerKeyboardModule(lua_State* L);
// Phase 3 modules
void registerRadioModule(lua_State* L);
void registerMeshModule(lua_State* L);
void registerAudioModule(lua_State* L);
void registerSynthModule(lua_State* L);
// Phase 4 modules
void registerStorageModule(lua_State* L);
void registerCryptoModule(lua_State* L);
void registerCompressionModule(lua_State* L);
// Identity lock-state bindings (issue #118)
void registerIdentityModule(lua_State* L);
// On-device documentation (embedded markdown)
void registerDocsModule(lua_State* L);
// GPS module
#include "bindings/gps_bindings.h"
// WiFi module
void registerWifiModule(lua_State* L);
void registerEspNowModule(lua_State* L);
void registerBleModule(lua_State* L);
void registerCompanionModule(lua_State* L);
void registerMeshtasticModule(lua_State* L);
// Net module (generic TCP + UDP sockets)
void registerNetModule(lua_State* L);
// Message bus module
#include "bindings/bus_bindings.h"
#include "bindings/timer_bindings.h"
// HTTP module
#include "bindings/http_bindings.h"
// OTA module (firmware update push server + rollback helpers)
#include "bindings/ota_bindings.h"
// NTP module (SNTP client wrapper)
#include "bindings/ntp_bindings.h"
#include "bindings/remote_bindings.h"
// Touch module (GT911 capacitive panel)
#include "bindings/touch_bindings.h"
// JPEG / PNG encode bindings + header peek helpers
#include "bindings/image_bindings.h"
// ez.debug.* (test-only): asyncio_stats, sd_remount, heap, last_panic.
#include "bindings/debug_bindings.h"
// ez.bench.* (test-only): scenario harness + boot profile timeline.
#include "bindings/bench_bindings.h"

LuaRuntime& LuaRuntime::instance() {
    static LuaRuntime runtime;
    return runtime;
}

LuaRuntime::~LuaRuntime() {
    shutdown();
}

void* LuaRuntime::luaAlloc(void* ud, void* ptr, size_t osize, size_t nsize) {
    LuaRuntime* self = static_cast<LuaRuntime*>(ud);

    // Free operation
    if (nsize == 0) {
        if (ptr != nullptr) {
            self->_memoryUsed -= osize;
            heap_caps_free(ptr);
        }
        return nullptr;
    }

    // Test-only ceiling (ez.debug.lua_mem_limit): refuse growth past it.
    if (self->_memoryLimit && nsize > osize &&
        self->_memoryUsed - (ptr ? osize : 0) + nsize > self->_memoryLimit) {
        return nullptr;
    }

    // Allocation or reallocation - always prefer PSRAM
    void* newPtr = nullptr;

    // Try PSRAM first
    if (ptr == nullptr) {
        newPtr = heap_caps_malloc(nsize, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    } else {
        newPtr = heap_caps_realloc(ptr, nsize, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    }

    // Fall back to internal RAM only if PSRAM allocation failed
    if (newPtr == nullptr) {
        if (ptr == nullptr) {
            newPtr = heap_caps_malloc(nsize, MALLOC_CAP_8BIT);
        } else {
            newPtr = heap_caps_realloc(ptr, nsize, MALLOC_CAP_8BIT);
        }
    }

    if (newPtr != nullptr) {
        self->_memoryUsed = self->_memoryUsed - osize + nsize;
    }

    return newPtr;
}

int LuaRuntime::errorHandler(lua_State* L) {
    const char* msg = lua_tostring(L, 1);
    if (msg == nullptr) {
        msg = "(error object is not a string)";
    }

    // Add traceback
    luaL_traceback(L, L, msg, 1);
    return 1;
}

void LuaRuntime::reportError(const char* error) {
    // Store error message
    strncpy(_lastError, error, sizeof(_lastError) - 1);
    _lastError[sizeof(_lastError) - 1] = '\0';

    // Log to serial
    LOG("Lua Error", "%s", error);

    // Force the full ring buffer to disk now. A caught Lua error
    // often precedes a hang, a state-corruption crash, or a panic
    // a few ticks later -- the periodic Lua flusher might never
    // get another chance to run. Cheap (one mkdir + one append),
    // and matches the persistence guarantees the user expects
    // when they go check /fs/logs/system.log after a crash.
    log_panic_flush("lua_error");

    // Call error callback if set
    if (_errorCallback) {
        _errorCallback(error);
    }
}

bool LuaRuntime::init() {
    if (_state != nullptr) {
        LOG("LuaRuntime", "Already initialized");
        return true;
    }

    LOG("LuaRuntime", "Initializing...");

    // Create Lua state with custom allocator
    _state = lua_newstate(luaAlloc, this);
    if (_state == nullptr) {
        reportError("Failed to create Lua state");
        return false;
    }

    // Open standard libraries
    luaL_openlibs(_state);


    // Create the ez namespace
    createEzNamespace();

    // Register all hardware modules
    registerAllModules();

    // Initialize async I/O system (worker task on Core 0)
    if (!AsyncIO::instance().init(_state)) {
        LOG("LuaRuntime", "Warning: AsyncIO init failed");
    }

    LOG("LuaRuntime", "Initialized, memory: %u bytes", _memoryUsed);
    return true;
}

void LuaRuntime::shutdown() {
    if (_state != nullptr) {
        http_bindings::shutdown();
        ota_bindings::shutdown();
        lua_close(_state);
        _state = nullptr;
        _memoryUsed = 0;
        LOG("LuaRuntime", "Shutdown complete");
    }
}

void LuaRuntime::createEzNamespace() {
    // Create the global 'ez' table
    lua_newtable(_state);
    lua_setglobal(_state, "ez");
}


void LuaRuntime::registerAllModules() {
    LOG("LuaRuntime", "Registering modules...");

    // Each module adds itself to the tdeck table
    registerSystemModule(_state);
    registerDisplayModule(_state);
    registerKeyboardModule(_state);

    // Phase 3 modules
    registerRadioModule(_state);
    registerMeshModule(_state);
    registerAudioModule(_state);
    registerSynthModule(_state);

    // Phase 4 modules
    registerStorageModule(_state);
    registerCryptoModule(_state);
    registerCompressionModule(_state);
    registerDocsModule(_state);
    // ez.identity registers after ez.mesh because its accessors reach
    // into the global `mesh` pointer; safe either way since it never
    // dereferences during registration, just at call time.
    registerIdentityModule(_state);

    // GPS module
    gps_bindings::registerBindings(_state);

    // Async I/O bindings (async_read, async_write, async_exists)
    AsyncIO::registerBindings(_state);

    // Message bus module
    registerBusModule(_state);

    // WiFi module
    registerWifiModule(_state);
    registerEspNowModule(_state);
    registerBleModule(_state);
    registerCompanionModule(_state);
    registerMeshtasticModule(_state);

    // Net module (socket-style TCP + UDP)
    registerNetModule(_state);

    // HTTP module
    http_bindings::registerBindings(_state);

    // OTA module (dev push server + rollback helpers)
    ota_bindings::registerBindings(_state);

    // NTP module (SNTP client wrapper)
    ntp_bindings::registerBindings(_state);

    // Remote control over WiFi (listener, pairing, paired hosts)
    remote_bindings::registerBindings(_state);

    // Touch module (GT911). Bus events are dispatched by
    // touch_bindings::update() called from the main loop.
    touch_bindings::registerBindings(_state);

    // ez.image (JPEG/PNG encode + header peek). Must run after the
    // display bindings have created the Sprite metatable -- this
    // pass appends encode_jpeg/encode_png methods to it.
    image_bindings::registerBindings(_state);

    // ez.debug.* test-only introspection (asyncio queue, sd remount,
    // heap fragmentation, reset_reason + coredump in one call). Last
    // so it can reach into AsyncIO / SDManager / esp-idf state once
    // everything else is wired up.
    debug_bindings::registerBindings(_state);

    // ez.bench.* test-only micro-benchmark harness + boot profile.
    // Same trust model as ez.debug.* -- not part of the public API.
    bench_bindings::registerBindings(_state);

    LOG("LuaRuntime", "Modules registered");
}

bool LuaRuntime::executeString(const char* script, const char* name) {
    if (_state == nullptr) {
        reportError("Lua not initialized");
        return false;
    }

    // Push error handler
    lua_pushcfunction(_state, errorHandler);
    int errfunc = lua_gettop(_state);

    // Load the script
    int status = luaL_loadbuffer(_state, script, strlen(script), name);
    if (status != LUA_OK) {
        const char* err = lua_tostring(_state, -1);
        reportError(err ? err : "Load error");
        lua_pop(_state, 2);  // error message and error handler
        return false;
    }

    // Execute with error handler
    status = lua_pcall(_state, 0, LUA_MULTRET, errfunc);
    if (status != LUA_OK) {
        const char* err = lua_tostring(_state, -1);
        reportError(err ? err : "Runtime error");
        lua_pop(_state, 2);  // error message and error handler
        return false;
    }

    lua_remove(_state, errfunc);  // Remove error handler
    return true;
}

bool LuaRuntime::executeFile(const char* path) {
    if (_state == nullptr) {
        reportError("Lua not initialized");
        return false;
    }

    // Path prefixes:
    //   $     - System scripts (embedded in firmware, e.g. "$boot.lua")
    //   /sd/  - SD card
    //   /fs/  - LittleFS
    //   /img/ - Embedded scripts by raw path (read-only)

    // Handle $ prefix: embedded system scripts (instant, no I/O)
    if (path[0] == '$') {
        embedded_lua::EmbeddedScript embedded(path);
        if (embedded) {
            return executeBuffer(embedded.data, embedded.size, path, "b");
        }
        char err[128];
        snprintf(err, sizeof(err), "System script not found: %s", path);
        reportError(err);
        return false;
    }

    // Handle explicit /sd/ path. Lock spans only the open->read->close
    // -- executeBuffer runs the Lua VM via lua_pcall and could itself
    // do SD I/O (or take many ms), so holding the SD mutex across it
    // would starve every other SD consumer for the script's lifetime.
    if (strncmp(path, "/sd/", 4) == 0) {
        const char* fsPath = path + 3;  // Strip "/sd"
        if (SDManager::ensureMounted()) {
            char* buffer = nullptr;
            size_t bytesRead = 0;
            {
                SDManager::ScopedLock lk;
                File file = SD.open(fsPath, "r");
                if (file) {
                    size_t fileSize = file.size();
                    buffer = (char*)heap_caps_malloc(fileSize + 1, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
                    if (buffer) {
                        bytesRead = file.read((uint8_t*)buffer, fileSize);
                        buffer[bytesRead] = '\0';
                    }
                    file.close();
                }
            }  // lk released before executeBuffer
            if (buffer) {
                bool result = executeBuffer(buffer, bytesRead, path);
                heap_caps_free(buffer);
                return result;
            }
        }
        char err[128];
        snprintf(err, sizeof(err), "Script not found on SD: %s", path);
        reportError(err);
        return false;
    }

    // Handle explicit /fs/ path
    if (strncmp(path, "/fs/", 4) == 0) {
        const char* fsPath = path + 3;  // Strip "/fs"
        File file = LittleFS.open(fsPath, "r");
        if (file) {
            size_t fileSize = file.size();
            char* buffer = (char*)heap_caps_malloc(fileSize + 1, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
            if (buffer) {
                size_t bytesRead = file.read((uint8_t*)buffer, fileSize);
                file.close();
                buffer[bytesRead] = '\0';
                bool result = executeBuffer(buffer, bytesRead, path);
                heap_caps_free(buffer);
                return result;
            }
            file.close();
        }
        char err[128];
        snprintf(err, sizeof(err), "Script not found on FS: %s", path);
        reportError(err);
        return false;
    }

    // Handle explicit /img/ path
    if (strncmp(path, "/img/", 5) == 0) {
        const char* embeddedPath = path + 4;  // Strip "/img"
        embedded_lua::EmbeddedScript embedded(embeddedPath);
        if (embedded) {
            return executeBuffer(embedded.data, embedded.size, path, "b");
        }
        char err[128];
        snprintf(err, sizeof(err), "Embedded script not found: %s", path);
        reportError(err);
        return false;
    }

    // Legacy /scripts/ paths: try SD > FS > embedded
    if (strncmp(path, "/scripts/", 9) == 0) {
        // 1. Try SD card. Same lock-narrowing pattern as the /sd/
        // branch above -- read into a buffer under the lock, release
        // before executeBuffer's lua_pcall.
        if (SDManager::ensureMounted()) {
            char* buffer = nullptr;
            size_t bytesRead = 0;
            {
                SDManager::ScopedLock lk;
                File file = SD.open(path, "r");
                if (file) {
                    size_t fileSize = file.size();
                    buffer = (char*)heap_caps_malloc(fileSize + 1, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
                    if (buffer) {
                        bytesRead = file.read((uint8_t*)buffer, fileSize);
                        buffer[bytesRead] = '\0';
                    }
                    file.close();
                }
            }
            if (buffer) {
                bool result = executeBuffer(buffer, bytesRead, path);
                heap_caps_free(buffer);
                return result;
            }
        }

        // 2. Try LittleFS
        File fsFile = LittleFS.open(path, "r");
        if (fsFile) {
            size_t fileSize = fsFile.size();
            char* buffer = (char*)heap_caps_malloc(fileSize + 1, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
            if (buffer) {
                size_t bytesRead = fsFile.read((uint8_t*)buffer, fileSize);
                fsFile.close();
                buffer[bytesRead] = '\0';
                bool result = executeBuffer(buffer, bytesRead, path);
                heap_caps_free(buffer);
                return result;
            }
            fsFile.close();
        }

        // 3. Fall back to embedded
        embedded_lua::EmbeddedScript embedded(path);
        if (embedded) {
            return executeBuffer(embedded.data, embedded.size, path, "b");
        }
    }

    // Script not found
    char err[128];
    snprintf(err, sizeof(err), "Script not found: %s", path);
    reportError(err);
    return false;
}

bool LuaRuntime::executeBuffer(const char* buffer, size_t size, const char* name,
                               const char* mode) {
    if (_state == nullptr) {
        reportError("Lua not initialized");
        return false;
    }

    // Push error handler
    lua_pushcfunction(_state, errorHandler);
    int errfunc = lua_gettop(_state);

    // Load the script from buffer
    int status = luaL_loadbufferx(_state, buffer, size, name, mode);
    if (status != LUA_OK) {
        const char* err = lua_tostring(_state, -1);
        reportError(err ? err : "Load error");
        lua_pop(_state, 2);  // error message and error handler
        return false;
    }

    // Execute with error handler
    status = lua_pcall(_state, 0, LUA_MULTRET, errfunc);
    if (status != LUA_OK) {
        const char* err = lua_tostring(_state, -1);
        reportError(err ? err : "Runtime error");
        lua_pop(_state, 2);  // error message and error handler
        return false;
    }

    lua_remove(_state, errfunc);  // Remove error handler
    return true;
}

bool LuaRuntime::callGlobalFunction(const char* name) {
    if (_state == nullptr) return false;

    // Push error handler
    lua_pushcfunction(_state, errorHandler);
    int errfunc = lua_gettop(_state);

    // Get the global function
    lua_getglobal(_state, name);
    if (!lua_isfunction(_state, -1)) {
        lua_pop(_state, 2);  // value and error handler
        return false;
    }

    // Call with no arguments
    int status = lua_pcall(_state, 0, 0, errfunc);
    if (status != LUA_OK) {
        const char* err = lua_tostring(_state, -1);
        reportError(err ? err : "Call error");
        lua_pop(_state, 2);
        return false;
    }

    lua_remove(_state, errfunc);
    return true;
}

uint32_t LuaRuntime::callGlobalFunctionIdleMs(const char* name) {
    if (_state == nullptr) return 0;
    lua_pushcfunction(_state, errorHandler);
    int errfunc = lua_gettop(_state);
    lua_getglobal(_state, name);
    if (!lua_isfunction(_state, -1)) {
        lua_pop(_state, 2);
        return 0;
    }
    if (lua_pcall(_state, 0, 1, errfunc) != LUA_OK) {
        const char* err = lua_tostring(_state, -1);
        reportError(err ? err : "Call error");
        lua_pop(_state, 2);
        return 0;
    }
    uint32_t ms = 0;
    if (lua_isnumber(_state, -1)) {
        lua_Integer v = lua_tointeger(_state, -1);
        if (v > 0) ms = v > 60000 ? 60000 : uint32_t(v);
    }
    lua_pop(_state, 2);
    return ms;
}

bool LuaRuntime::callTableMethod(int tableRef, const char* method) {
    if (_state == nullptr) return false;

    // Push error handler
    lua_pushcfunction(_state, errorHandler);
    int errfunc = lua_gettop(_state);

    // Push the table from registry
    lua_rawgeti(_state, LUA_REGISTRYINDEX, tableRef);
    if (!lua_istable(_state, -1)) {
        lua_pop(_state, 2);
        return false;
    }

    // Get the method
    lua_getfield(_state, -1, method);
    if (!lua_isfunction(_state, -1)) {
        lua_pop(_state, 3);  // method, table, error handler
        return false;
    }

    // Push table as first argument (self)
    lua_pushvalue(_state, -2);

    // Call method(self)
    int status = lua_pcall(_state, 1, 0, errfunc);
    if (status != LUA_OK) {
        const char* err = lua_tostring(_state, -1);
        reportError(err ? err : "Method call error");
        lua_pop(_state, 3);
        return false;
    }

    lua_pop(_state, 1);  // table
    lua_remove(_state, errfunc);
    return true;
}

bool LuaRuntime::callTableMethod(int tableRef, const char* method, int arg1) {
    if (_state == nullptr) return false;

    // Push error handler
    lua_pushcfunction(_state, errorHandler);
    int errfunc = lua_gettop(_state);

    // Push the table from registry
    lua_rawgeti(_state, LUA_REGISTRYINDEX, tableRef);
    if (!lua_istable(_state, -1)) {
        lua_pop(_state, 2);
        return false;
    }

    // Get the method
    lua_getfield(_state, -1, method);
    if (!lua_isfunction(_state, -1)) {
        lua_pop(_state, 3);
        return false;
    }

    // Push table as first argument (self)
    lua_pushvalue(_state, -2);

    // Push additional argument
    lua_pushinteger(_state, arg1);

    // Call method(self, arg1)
    int status = lua_pcall(_state, 2, 0, errfunc);
    if (status != LUA_OK) {
        const char* err = lua_tostring(_state, -1);
        reportError(err ? err : "Method call error");
        lua_pop(_state, 3);
        return false;
    }

    lua_pop(_state, 1);  // table
    lua_remove(_state, errfunc);
    return true;
}

int LuaRuntime::createRef() {
    if (_state == nullptr) return LUA_NOREF;
    return luaL_ref(_state, LUA_REGISTRYINDEX);
}

void LuaRuntime::pushRef(int ref) {
    if (_state == nullptr || ref == LUA_NOREF) return;
    lua_rawgeti(_state, LUA_REGISTRYINDEX, ref);
}

void LuaRuntime::releaseRef(int ref) {
    if (_state == nullptr || ref == LUA_NOREF) return;
    luaL_unref(_state, LUA_REGISTRYINDEX, ref);
}

// Defined in system_bindings.cpp; samples the battery for the charging detector.
extern void sampleChargingTrend();

void LuaRuntime::update() {
    if (_state == nullptr) return;

    sampleChargingTrend();

    // Process pending timers
    processLuaTimers();

    // Process async I/O completions (resumes waiting coroutines)
    AsyncIO::instance().update();

    // Process HTTP responses (resumes waiting coroutines)
    http_bindings::update(_state);

    // Pump the dev OTA web server when it's running. Runs from the
    // Lua update loop so the bus events it posts land on the same
    // tick as everything else.
    ota_bindings::update();

    // Process message bus (delivers queued messages to subscribers)
    MessageBus::instance().process(_state);

    // Note: GC is handled by Lua-side scheduler every 2 seconds
    // Running per-frame GC here was redundant (~100 calls/sec vs 0.5/sec)
}

bool LuaRuntime::reloadScripts() {
    if (_state == nullptr) {
        reportError("Lua not initialized");
        return false;
    }

    LOG("LuaRuntime", "Reloading scripts...");

    // Force garbage collection before reload
    collectGarbage();

    // Clear the package.loaded table to force re-require of modules
    lua_getglobal(_state, "package");
    if (lua_istable(_state, -1)) {
        lua_getfield(_state, -1, "loaded");
        if (lua_istable(_state, -1)) {
            // Iterate and clear non-standard modules
            lua_pushnil(_state);
            while (lua_next(_state, -2) != 0) {
                const char* key = lua_tostring(_state, -2);
                // Keep standard libraries, clear user scripts
                if (key && strncmp(key, "scripts/", 8) == 0) {
                    lua_pushnil(_state);
                    lua_setfield(_state, -4, key);
                }
                lua_pop(_state, 1);
            }
        }
        lua_pop(_state, 1);
    }
    lua_pop(_state, 1);

    LOG("LuaRuntime", "Scripts reloaded");
    return true;
}

bool LuaRuntime::reloadBootScript() {
    if (_state == nullptr) {
        reportError("Lua not initialized");
        return false;
    }

    LOG("LuaRuntime", "Reloading boot script...");

    // Clear cached modules
    reloadScripts();

    // Execute boot script again
    return executeFile("$boot.lua");
}

void LuaRuntime::collectGarbage() {
    if (_state == nullptr) return;

    size_t before = _memoryUsed;
    lua_gc(_state, LUA_GCCOLLECT, 0);
    size_t after = _memoryUsed;

    LOG("LuaRuntime", "GC: freed %u bytes (was %u, now %u)",
                  before - after, before, after);
}

void LuaRuntime::setGCPause(int pause) {
    if (_state == nullptr) return;
    lua_gc(_state, LUA_GCSETPAUSE, pause);
}

void LuaRuntime::setGCStepMul(int stepmul) {
    if (_state == nullptr) return;
    lua_gc(_state, LUA_GCSETSTEPMUL, stepmul);
}

bool LuaRuntime::isLowMemory() const {
    return getAvailableMemory() < 32768;  // Less than 32KB available
}

size_t LuaRuntime::getAvailableMemory() const {
    return heap_caps_get_free_size(MALLOC_CAP_8BIT);
}
