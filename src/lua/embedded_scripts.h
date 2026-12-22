// Embedded Lua scripts interface
// When NO_EMBEDDED_SCRIPTS is defined, provides inline null implementations
// Otherwise, the functions are implemented by the auto-generated
// embedded_lua_scripts.cpp (scripts/embed_lua_scripts.py).
//
// Scripts are stored in flash as raw-deflated Lua bytecode. load_script()
// inflates one into a fresh PSRAM buffer; the caller owns it and must
// free() it (EmbeddedScript below does that automatically).

#pragma once

#include <cstddef>
#include <cstdlib>

namespace embedded_lua {

#ifdef NO_EMBEDDED_SCRIPTS

// SD-card-only build: no embedded scripts, load from SD instead
inline char* load_script(const char* path, size_t* out_size = nullptr) {
    (void)path;
    if (out_size) *out_size = 0;
    return nullptr;
}
inline bool has_script(const char* path) { (void)path; return false; }
inline size_t get_script_count() { return 0; }
inline size_t get_total_size() { return 0; }
inline const char* get_script_path(size_t index) { (void)index; return nullptr; }
inline size_t get_script_size(size_t index) { (void)index; return 0; }

#else

// Inflate the script at path into a new NUL-terminated buffer (free()).
// nullptr if not found or out of memory.
char* load_script(const char* path, size_t* out_size = nullptr);
// True if a script exists at path; does not inflate.
bool has_script(const char* path);
size_t get_script_count();
// Sum of inflated script sizes.
size_t get_total_size();
const char* get_script_path(size_t index);
// Inflated size of the script at index.
size_t get_script_size(size_t index);

#endif

// Owns an inflated script for the duration of a scope.
struct EmbeddedScript {
    char* data = nullptr;
    size_t size = 0;
    explicit EmbeddedScript(const char* path) { data = load_script(path, &size); }
    ~EmbeddedScript() { free(data); }
    EmbeddedScript(const EmbeddedScript&) = delete;
    EmbeddedScript& operator=(const EmbeddedScript&) = delete;
    explicit operator bool() const { return data != nullptr; }
};

} // namespace embedded_lua
