#pragma once

#include <Arduino.h>
#include <functional>

// Forward declarations to avoid including full Lua headers everywhere
struct lua_State;

// Callback types for Lua events
using LuaErrorCallback = std::function<void(const char* error)>;

// Lua runtime manager - singleton for managing the Lua state
class LuaRuntime {
public:
    // Get singleton instance
    static LuaRuntime& instance();

    // Prevent copying
    LuaRuntime(const LuaRuntime&) = delete;
    LuaRuntime& operator=(const LuaRuntime&) = delete;

    // Initialize the Lua runtime with PSRAM-backed memory
    bool init();

    // Shutdown and cleanup
    void shutdown();

    // Check if initialized
    bool isInitialized() const { return _state != nullptr; }

    // Get the raw Lua state (for advanced usage)
    lua_State* getState() { return _state; }

    // Load and execute a script from string
    bool executeString(const char* script, const char* name = "chunk");

    // Load and execute a script from buffer with explicit size
    // mode is passed to luaL_loadbufferx: "t" (source only) for anything
    // read from a filesystem, "b" for firmware-embedded bytecode.
    bool executeBuffer(const char* buffer, size_t size, const char* name = "chunk",
                       const char* mode = "t");

    // Load and execute an embedded script by path (e.g., "/scripts/boot.lua")
    bool executeFile(const char* path);

    // Call a global Lua function with no arguments
    bool callGlobalFunction(const char* name);

    // Call a global function with no arguments and read its first
    // result as a non-negative integer number of milliseconds. Returns 0
    // when the function is missing, errors, or returns a non-number,
    // so a main_loop that returns nothing keeps the loop spinning.
    uint32_t callGlobalFunctionIdleMs(const char* name);

    // Call a method on a Lua table (e.g., screen:render())
    // tableRef is a registry reference to the table
    bool callTableMethod(int tableRef, const char* method);
    bool callTableMethod(int tableRef, const char* method, int arg1);

    // Create a reference to the value on top of the stack
    int createRef();

    // Push a referenced value onto the stack
    void pushRef(int ref);

    // Release a reference
    void releaseRef(int ref);

    // Register all ez.* modules
    void registerAllModules();

    // Get memory usage info
    size_t getMemoryUsed() const { return _memoryUsed; }
    // Test-only ceiling on the Lua heap (bytes, 0 = none); allocations
    // that would grow past it fail as if PSRAM were exhausted. Set by
    // ez.debug.lua_mem_limit to exercise out-of-memory paths.
    void setMemoryLimit(size_t limit) { _memoryLimit = limit; }

    // Error handling
    void setErrorCallback(LuaErrorCallback callback) { _errorCallback = callback; }
    const char* getLastError() const { return _lastError; }

    // Process pending timers and coroutines (call from main loop)
    void update();

    // Hot reload support
    bool reloadScripts();
    bool reloadBootScript();

    // Garbage collection control
    void collectGarbage();
    void setGCPause(int pause);
    void setGCStepMul(int stepmul);

    // Memory pressure handling
    bool isLowMemory() const;
    size_t getAvailableMemory() const;

private:
    LuaRuntime() = default;
    ~LuaRuntime();

    lua_State* _state = nullptr;
    size_t _memoryUsed = 0;
    size_t _memoryLimit = 0;
    char _lastError[256] = {0};
    LuaErrorCallback _errorCallback = nullptr;

    // Custom allocator for PSRAM support
    static void* luaAlloc(void* ud, void* ptr, size_t osize, size_t nsize);

    // Error handler for protected calls
    static int errorHandler(lua_State* L);

    // Report error to callback and serial
    void reportError(const char* error);

    // Create the ez global table
    void createEzNamespace();

};

// Convenience macro to get the Lua state
#define LUA_STATE LuaRuntime::instance().getState()
