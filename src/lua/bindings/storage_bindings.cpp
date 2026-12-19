// ez.storage module bindings
// Provides file I/O for LittleFS and SD card

#include "../lua_bindings.h"
#include "../embedded_scripts.h"
#include "../async.h"
#include "../../config.h"
#include "../../hardware/sd_manager.h"
#include <Arduino.h>
#include <LittleFS.h>
#include <SD.h>
#include <SPI.h>
#include <Preferences.h>
#include <ArduinoJson.h>
#include <nvs.h>

// @module ez.storage
// @brief File I/O for internal flash (LittleFS) and SD card
// @description
// File paths containing NUL bytes or parent (..) components are rejected.
// Mount points:
//   /sd/  - SD card (removable, for maps, logs, large files)
//   /fs/  - LittleFS internal flash (for user data)
//   /img/ - Embedded scripts (read-only, compiled into firmware)
// Script loading uses /scripts/ paths with overlay: SD > FS > embedded.
// The /img/ mount point is for file browsing; internally maps to /scripts/.
// Also provides persistent key-value preferences stored in NVS flash.
// @end

// Storage state. SD lifecycle (mount + remount + lock) is delegated to
// hardware/sd_manager so the same shared state is honoured by the Lua
// bindings, the AsyncIO worker on Core 0, and the USB MSC subsystem.
static Preferences prefs;
static bool prefsOpened = false;

// Mount point prefixes
static const char* MOUNT_SD = "/sd";
static const char* MOUNT_FS = "/fs";
static const char* MOUNT_IMG = "/img";

static bool initSD() { return SDManager::ensureMounted(); }

// Push a byte count. Lua here is built with LUA_32BITS, so lua_Integer is
// 32-bit and an SD card over 2 GiB would wrap (a 32 GB card read as
// 1.37 GB). Values that fit stay integers; larger ones become floats,
// exact to a few KiB at card sizes.
static void pushBytes(lua_State* L, uint64_t bytes) {
    if (bytes <= (uint64_t)LUA_MAXINTEGER) {
        lua_pushinteger(L, (lua_Integer)bytes);
    } else {
        lua_pushnumber(L, (lua_Number)bytes);
    }
}

// RAII lock that's held only for SD operations. LittleFS calls construct
// a no-op instance and pay nothing. Used by every LUA_FUNCTION that
// touches the filesystem so the open AND subsequent read/write/close
// run under one continuous lock -- otherwise the AsyncIO worker on
// Core 0 could call SD.end() between our open and our read and tear
// FATFS out from under our File handle.
struct SDOpScope {
    bool held;
    explicit SDOpScope(fs::FS* fs) : held(fs == &SD) {
        if (held) SDManager::lock();
    }
    ~SDOpScope() {
        if (held) SDManager::unlock();
    }
    SDOpScope(const SDOpScope&) = delete;
    SDOpScope& operator=(const SDOpScope&) = delete;
};

// Local alias so existing call sites keep their shape; the actual retry
// logic lives in SDManager so the AsyncIO worker on Core 0 and other
// callers (copy_file, etc) can share it.
static inline File openWithRetry(fs::FS* fs, const char* path, const char* mode) {
    return SDManager::openWithRetry(fs, path, mode);
}

// Ensure preferences are open
static void ensurePrefs() {
    if (!prefsOpened) {
        prefs.begin("lua_storage", false);
        prefsOpened = true;
    }
}

// Filesystem type enum
enum class FSType { SD_CARD, LITTLEFS, EMBEDDED, VIRTUAL_ROOT, INVALID };

// Preserve Lua's byte length before any filesystem C-string conversion.
static const char* checkStoragePath(lua_State* L, int arg) {
    size_t len;
    const char* path = luaL_checklstring(L, arg, &len);
    if (memchr(path, '\0', len)) return ""; // Existing invalid-path result
    return path;
}

// Helper to determine which filesystem to use based on path
// Returns filesystem type and adjusts path for the underlying FS
static FSType getFSType(const char* path, const char** adjustedPath) {
    // Reject complete parent components, including FAT's backslash separator.
    for (const char* start = path; *start;) {
        const char* end = start;
        while (*end && *end != '/' && *end != '\\') ++end;
        if (end - start == 2 && start[0] == '.' && start[1] == '.') {
            *adjustedPath = path;
            return FSType::INVALID;
        }
        start = *end ? end + 1 : end;
    }
    // Virtual root - list mount points
    if (strcmp(path, "/") == 0) {
        *adjustedPath = "/";
        return FSType::VIRTUAL_ROOT;
    }

    // SD card: /sd or /sd/...
    if (strncmp(path, "/sd/", 4) == 0) {
        *adjustedPath = path + 3;  // Skip "/sd", keep leading "/"
        return FSType::SD_CARD;
    }
    if (strcmp(path, "/sd") == 0) {
        *adjustedPath = "/";
        return FSType::SD_CARD;
    }

    // LittleFS: /fs or /fs/...
    if (strncmp(path, "/fs/", 4) == 0) {
        *adjustedPath = path + 3;  // Skip "/fs", keep leading "/"
        return FSType::LITTLEFS;
    }
    if (strcmp(path, "/fs") == 0) {
        *adjustedPath = "/";
        return FSType::LITTLEFS;
    }

    // Embedded: /img or /img/...
    if (strncmp(path, "/img/", 5) == 0) {
        *adjustedPath = path + 4;  // Skip "/img", keep leading "/"
        return FSType::EMBEDDED;
    }
    if (strcmp(path, "/img") == 0) {
        *adjustedPath = "/";
        return FSType::EMBEDDED;
    }

    // Invalid path - doesn't start with a known mount point
    *adjustedPath = path;
    return FSType::INVALID;
}

// Legacy helper for backwards compatibility - returns fs::FS* for SD/LittleFS
static fs::FS* getFS(const char* path, const char** adjustedPath) {
    FSType type = getFSType(path, adjustedPath);

    if (type == FSType::SD_CARD) {
        if (!initSD()) {
            return nullptr;
        }
        return &SD;
    }

    if (type == FSType::LITTLEFS) {
        return &LittleFS;
    }

    // For embedded or invalid, return nullptr
    return nullptr;
}

// @lua ez.storage.read_bytes(path, offset, length) -> string
// @brief Read bytes from file at specific offset (for random access)
// @description Reads a specific range of bytes from a file without loading the
// entire file into memory. Useful for reading headers, seeking within large
// files, or implementing file formats with random access. The read is buffered
// in PSRAM when available (falls back to internal heap), so country-scale map
// indexes and other ~1 MB blocks load in a single call. For larger blobs, call
// in a loop with successive offsets — each call is still a single file open.
// @param path File path (prefix /sd/ for SD card)
// @param offset Byte offset to start reading from (0-based)
// @param length Number of bytes to read (max 1048576 — 1 MB per call)
// @return Binary data as string, or nil with error message
// @example
// -- Read file header (first 16 bytes)
// local header = ez.storage.read_bytes("/sd/maps/tiles.bin", 0, 16)
// -- Stream a multi-megabyte file in 64KB chunks
// local offset = 0
// while true do
//     local chunk = ez.storage.read_bytes("/sd/huge.bin", offset, 65536)
//     if not chunk or #chunk == 0 then break end
//     process(chunk); offset = offset + #chunk
// end
// @end
LUA_FUNCTION(l_storage_read_bytes) {
    LUA_CHECK_ARGC(L, 3);
    const char* path = checkStoragePath(L, 1);
    lua_Integer offset = luaL_checkinteger(L, 2);
    lua_Integer length = luaL_checkinteger(L, 3);

    // Safety ceiling: 1 MB matches read_file's limit and keeps a single
    // call from starving the internal heap when PSRAM fallback isn't
    // available. Callers that legitimately need more should stream in a
    // loop with successive offsets.
    const lua_Integer MAX_READ = 1 * 1024 * 1024;
    if (offset < 0 || length <= 0) {
        lua_pushnil(L);
        lua_pushstring(L, "Invalid offset or length");
        return 2;
    }
    if (length > MAX_READ) {
        lua_pushnil(L);
        lua_pushfstring(L,
            "requested %I bytes exceeds 1 MB per-call limit — "
            "call in a loop with smaller chunks or use "
            "ez.storage.async_read_bytes",
            (lua_Integer)length);
        return 2;
    }

    const char* adjustedPath;
    fs::FS* fs = getFS(path, &adjustedPath);
    if (!fs) {
        lua_pushnil(L);
        lua_pushstring(L, "SD card not available");
        return 2;
    }
    // Hold the SD lock for the full open->read->close so a remount on
    // Core 0 can't tear FATFS out from under our File handle mid-read.
    SDOpScope sdLock(fs);

    File file = openWithRetry(fs, adjustedPath, "r");
    if (!file) {
        lua_pushnil(L);
        lua_pushstring(L, "File not found");
        return 2;
    }

    size_t fileSize = file.size();
    if ((size_t)offset >= fileSize) {
        file.close();
        lua_pushnil(L);
        lua_pushstring(L, "Offset beyond file end");
        return 2;
    }

    // Clamp length to available data
    size_t availableBytes = fileSize - offset;
    if ((size_t)length > availableBytes) {
        length = availableBytes;
    }

    // Prefer PSRAM so multi-hundred-KB reads don't starve the internal
    // heap; fall back to malloc on boards without PSRAM.
    char* buffer = (char*)ps_malloc(length);
    if (!buffer) {
        buffer = (char*)malloc(length);
    }
    if (!buffer) {
        file.close();
        lua_pushnil(L);
        lua_pushstring(L, "Out of memory");
        return 2;
    }

    file.seek(offset);
    // Some FS backends return short reads even for in-range offsets, so
    // loop until we've filled the requested length or the underlying
    // readBytes reports zero progress (EOF / I/O error).
    size_t totalRead = 0;
    while (totalRead < (size_t)length) {
        size_t n = file.readBytes(buffer + totalRead, length - totalRead);
        if (n == 0) break;
        totalRead += n;
    }
    file.close();

    if (totalRead != (size_t)length) {
        free(buffer);
        lua_pushnil(L);
        lua_pushfstring(L, "Read incomplete: got %I of %I bytes",
                        (lua_Integer)totalRead, (lua_Integer)length);
        return 2;
    }

    lua_pushlstring(L, buffer, length);
    free(buffer);
    return 1;
}

// @lua ez.storage.file_size(path) -> integer
// @brief Get file size in bytes
// @description Returns the size of a file in bytes. Useful for checking if a file
// is empty, allocating buffers, or calculating offsets for random access reads.
// @param path File path (prefix /sd/ for SD card)
// @return File size in bytes, or nil with error message if file not found
// @example
// local size = ez.storage.file_size("/config.json")
// if size then
//     print("Config file is", size, "bytes")
// end
// @end
LUA_FUNCTION(l_storage_file_size) {
    LUA_CHECK_ARGC(L, 1);
    const char* path = checkStoragePath(L, 1);

    const char* adjustedPath;
    fs::FS* fs = getFS(path, &adjustedPath);
    if (!fs) {
        lua_pushnil(L);
        lua_pushstring(L, "SD card not available");
        return 2;
    }
    SDOpScope sdLock(fs);

    File file = openWithRetry(fs, adjustedPath, "r");
    if (!file) {
        lua_pushnil(L);
        lua_pushstring(L, "File not found");
        return 2;
    }

    size_t size = file.size();
    file.close();

    lua_pushinteger(L, size);
    return 1;
}

// @lua ez.storage.read_file(path) -> string
// @brief Read entire file contents
// @description Reads an entire file into memory and returns it as a string. Files
// up to 1MB are supported. For larger files or binary data, use read_bytes() for
// random access. Paths starting with /sd/ read from SD card, others from LittleFS.
// @param path File path (prefix /sd/ for SD card)
// @return File content as string, or nil with error message
// @example
// local content = ez.storage.read_file("/config.json")
// if content then
//     local config = ez.storage.json_decode(content)
// end
// @end
LUA_FUNCTION(l_storage_read_file) {
    LUA_CHECK_ARGC(L, 1);
    const char* path = checkStoragePath(L, 1);

    const char* adjustedPath;
    FSType fsType = getFSType(path, &adjustedPath);

    // Handle embedded files (/img/... maps to /scripts/... in embedded)
    if (fsType == FSType::EMBEDDED) {
        // Map /img/... to /scripts/... for embedded lookup
        char embeddedPath[256];
        snprintf(embeddedPath, sizeof(embeddedPath), "/scripts%s", adjustedPath);

        size_t size = 0;
        const char* content = embedded_lua::get_script(embeddedPath, &size);
        if (content) {
            lua_pushlstring(L, content, size);
            return 1;
        }
        lua_pushnil(L);
        lua_pushstring(L, "Embedded file not found");
        return 2;
    }

    // Handle invalid paths
    if (fsType == FSType::INVALID || fsType == FSType::VIRTUAL_ROOT) {
        lua_pushnil(L);
        lua_pushstring(L, "Invalid path - use /sd/, /fs/, or /img/");
        return 2;
    }

    fs::FS* fs = getFS(path, &adjustedPath);
    if (!fs) {
        lua_pushnil(L);
        lua_pushstring(L, "Filesystem not available");
        return 2;
    }
    SDOpScope sdLock(fs);

    File file = openWithRetry(fs, adjustedPath, "r");
    if (!file) {
        lua_pushnil(L);
        lua_pushstring(L, "File not found");
        return 2;
    }

    size_t size = file.size();
    if (size > 1024 * 1024) {  // 1MB limit
        file.close();
        lua_pushnil(L);
        lua_pushstring(L, "File too large");
        return 2;
    }

    char* buffer = (char*)malloc(size + 1);
    if (!buffer) {
        file.close();
        lua_pushnil(L);
        lua_pushstring(L, "Out of memory");
        return 2;
    }

    file.readBytes(buffer, size);
    buffer[size] = '\0';
    file.close();

    lua_pushlstring(L, buffer, size);
    free(buffer);
    return 1;
}

// @lua ez.storage.write_file(path, content) -> boolean
// @brief Write content to file (creates/overwrites)
// @description Creates a new file or overwrites an existing file with the given
// content. Parent directories must already exist. For binary data, pass a string
// with binary bytes. Use append_file() to add to existing file instead.
// @param path File path (prefix /sd/ for SD card)
// @param content Content to write (string, can be binary)
// @return true if successful, or false with error message
// @example
// local config = {brightness = 200, volume = 80}
// local json = ez.storage.json_encode(config)
// ez.storage.write_file("/config.json", json)
// @end
LUA_FUNCTION(l_storage_write_file) {
    LUA_CHECK_ARGC(L, 2);
    const char* path = checkStoragePath(L, 1);
    size_t len;
    const char* content = luaL_checklstring(L, 2, &len);

    const char* adjustedPath;
    fs::FS* fs = getFS(path, &adjustedPath);
    if (!fs) {
        lua_pushboolean(L, false);
        lua_pushstring(L, "SD card not available");
        return 2;
    }
    SDOpScope sdLock(fs);

    File file = openWithRetry(fs, adjustedPath, "w");
    if (!file) {
        lua_pushboolean(L, false);
        lua_pushstring(L, "Cannot create file");
        return 2;
    }

    size_t written = file.write((const uint8_t*)content, len);
    file.close();

    if (written != len) {
        lua_pushboolean(L, false);
        lua_pushstring(L, "Write incomplete");
        return 2;
    }

    lua_pushboolean(L, true);
    return 1;
}

// @lua ez.storage.append_file(path, content) -> boolean
// @brief Append content to file
// @description Adds content to the end of an existing file, or creates the file
// if it doesn't exist. Useful for logging, collecting data, or building files
// incrementally.
// @param path File path (prefix /sd/ for SD card)
// @param content Content to append
// @return true if successful, or false with error message
// @example
// -- Append to log file
// local timestamp = os.date("%Y-%m-%d %H:%M:%S")
// ez.storage.append_file("/sd/log.txt", timestamp .. " System started\n")
// @end
LUA_FUNCTION(l_storage_append_file) {
    LUA_CHECK_ARGC(L, 2);
    const char* path = checkStoragePath(L, 1);
    size_t len;
    const char* content = luaL_checklstring(L, 2, &len);

    const char* adjustedPath;
    fs::FS* fs = getFS(path, &adjustedPath);
    if (!fs) {
        lua_pushboolean(L, false);
        lua_pushstring(L, "SD card not available");
        return 2;
    }
    SDOpScope sdLock(fs);

    File file = openWithRetry(fs, adjustedPath, "a");
    if (!file) {
        lua_pushboolean(L, false);
        lua_pushstring(L, "Cannot open file");
        return 2;
    }

    size_t written = file.write((const uint8_t*)content, len);
    file.close();

    if (written != len) {
        lua_pushboolean(L, false);
        lua_pushstring(L, "Write incomplete");
        return 2;
    }

    lua_pushboolean(L, true);
    return 1;
}

// @lua ez.storage.write_at(path, offset, data) -> boolean
// @brief Patch bytes at a specific offset in an existing file
// @description Opens the file in read/write mode, seeks to `offset`, and
// writes `data` over the existing bytes. The file must already exist and
// already cover `offset + #data` bytes; this binding never extends the
// file. Useful for patching headers (e.g. flipping a closed-flag byte)
// without reading the whole file into RAM. Mirrors the remote-control
// protocol's WRITE_AT command (0x0B).
// @param path File path (prefix /sd/ for SD card)
// @param offset Byte offset to start writing at (0-based)
// @param data Bytes to write
// @return true if successful, or false with error message
// @example
// -- Flip header byte 6 from 0x00 to 0x01 without rewriting the file.
// ez.storage.write_at("/sd/tracks/0.eztrack", 6, string.char(0x01))
// @end
LUA_FUNCTION(l_storage_write_at) {
    LUA_CHECK_ARGC(L, 3);
    const char* path = checkStoragePath(L, 1);
    lua_Integer offset = luaL_checkinteger(L, 2);
    size_t len;
    const char* data = luaL_checklstring(L, 3, &len);

    if (offset < 0) {
        lua_pushboolean(L, false);
        lua_pushstring(L, "offset must be >= 0");
        return 2;
    }

    const char* adjustedPath;
    fs::FS* fs = getFS(path, &adjustedPath);
    if (!fs) {
        lua_pushboolean(L, false);
        lua_pushstring(L, "SD card not available");
        return 2;
    }
    SDOpScope sdLock(fs);

    // "r+" = open existing for read+write without truncating; refuses to
    // create the file. We don't want to silently extend a missing file
    // into one full of garbage bytes.
    File file = openWithRetry(fs, adjustedPath, "r+");
    if (!file) {
        lua_pushboolean(L, false);
        lua_pushstring(L, "Cannot open file");
        return 2;
    }

    if ((size_t)offset + len > file.size()) {
        file.close();
        lua_pushboolean(L, false);
        lua_pushstring(L, "offset + len past end of file");
        return 2;
    }

    if (!file.seek((uint32_t)offset)) {
        file.close();
        lua_pushboolean(L, false);
        lua_pushstring(L, "seek failed");
        return 2;
    }

    size_t written = file.write((const uint8_t*)data, len);
    file.close();

    if (written != len) {
        lua_pushboolean(L, false);
        lua_pushstring(L, "Write incomplete");
        return 2;
    }

    lua_pushboolean(L, true);
    return 1;
}

// @lua ez.storage.exists(path) -> boolean
// @brief Check if file or directory exists
// @description Checks whether a file or directory exists at the given path.
// Use before reading to avoid errors, or before writing to check for existing files.
// @param path Path to check (prefix /sd/ for SD card)
// @return true if file or directory exists
// @example
// if ez.storage.exists("/config.json") then
//     local content = ez.storage.read_file("/config.json")
// else
//     print("Config not found, using defaults")
// end
// @end
LUA_FUNCTION(l_storage_exists) {
    LUA_CHECK_ARGC(L, 1);
    const char* path = checkStoragePath(L, 1);

    const char* adjustedPath;
    FSType fsType = getFSType(path, &adjustedPath);

    // Virtual root always exists
    if (fsType == FSType::VIRTUAL_ROOT) {
        lua_pushboolean(L, true);
        return 1;
    }

    // Check embedded files (/img/... maps to /scripts/... in embedded)
    if (fsType == FSType::EMBEDDED) {
        // Map /img/... to /scripts/... for embedded lookup
        char embeddedPath[256];
        snprintf(embeddedPath, sizeof(embeddedPath), "/scripts%s", adjustedPath);
        size_t embeddedPathLen = strlen(embeddedPath);

        // Check if it's an embedded script
        const char* content = embedded_lua::get_script(embeddedPath, nullptr);
        if (content) {
            lua_pushboolean(L, true);
            return 1;
        }
        // Check if it's an embedded directory (has children)
        size_t count = embedded_lua::get_script_count();
        for (size_t i = 0; i < count; i++) {
            const char* scriptPath = embedded_lua::get_script_path(i);
            if (scriptPath && strncmp(scriptPath, embeddedPath, embeddedPathLen) == 0) {
                char nextChar = scriptPath[embeddedPathLen];
                if (nextChar == '/' || nextChar == '\0') {
                    lua_pushboolean(L, true);
                    return 1;
                }
            }
        }
        lua_pushboolean(L, false);
        return 1;
    }

    // Invalid path
    if (fsType == FSType::INVALID) {
        lua_pushboolean(L, false);
        return 1;
    }

    fs::FS* fs = getFS(path, &adjustedPath);
    if (!fs) {
        lua_pushboolean(L, false);
        return 1;
    }
    SDOpScope sdLock(fs);

    lua_pushboolean(L, fs->exists(adjustedPath));
    return 1;
}

// @lua ez.storage.remove(path) -> boolean
// @brief Delete a file
// @description Permanently deletes a file. Cannot be undone. For directories, use
// rmdir() instead (directory must be empty). Returns false if file doesn't exist
// or couldn't be deleted.
// @param path File path to delete (prefix /sd/ for SD card)
// @return true if file was deleted
// @example
// if ez.storage.remove("/sd/old_backup.json") then
//     print("Backup deleted")
// end
// @end
LUA_FUNCTION(l_storage_remove) {
    LUA_CHECK_ARGC(L, 1);
    const char* path = checkStoragePath(L, 1);

    const char* adjustedPath;
    fs::FS* fs = getFS(path, &adjustedPath);
    if (!fs) {
        lua_pushboolean(L, false);
        return 1;
    }
    SDOpScope sdLock(fs);

    lua_pushboolean(L, fs->remove(adjustedPath));
    return 1;
}

// @lua ez.storage.rename(old_path, new_path) -> boolean
// @brief Rename or move a file
// @description Renames a file or moves it to a different location within the same
// filesystem. Both paths must be on the same filesystem (both SD or both LittleFS).
// Can also be used to move files between directories.
// @param old_path Current file path
// @param new_path New file path
// @return true if renamed successfully
// @example
// -- Rename a file
// ez.storage.rename("/temp.txt", "/final.txt")
// -- Move to different directory
// ez.storage.rename("/downloads/file.txt", "/documents/file.txt")
// @end
LUA_FUNCTION(l_storage_rename) {
    LUA_CHECK_ARGC(L, 2);
    const char* oldPath = checkStoragePath(L, 1);
    const char* newPath = checkStoragePath(L, 2);

    const char* adjustedOld;
    const char* adjustedNew;
    fs::FS* fsOld = getFS(oldPath, &adjustedOld);
    fs::FS* fsNew = getFS(newPath, &adjustedNew);

    if (!fsOld || !fsNew || fsOld != fsNew) {
        lua_pushboolean(L, false);
        return 1;
    }
    SDOpScope sdLock(fsOld);

    lua_pushboolean(L, fsOld->rename(adjustedOld, adjustedNew));
    return 1;
}

// @lua ez.storage.mkdir(path) -> boolean
// @brief Create directory
// @description Creates a new directory. Parent directories must already exist.
// Returns false if directory already exists or creation failed.
// @param path Directory path to create (prefix /sd/ for SD card)
// @return true if directory was created
// @example
// ez.storage.mkdir("/sd/logs")
// ez.storage.mkdir("/sd/logs/2024")
// @end
LUA_FUNCTION(l_storage_mkdir) {
    LUA_CHECK_ARGC(L, 1);
    const char* path = checkStoragePath(L, 1);

    const char* adjustedPath;
    fs::FS* fs = getFS(path, &adjustedPath);
    if (!fs) {
        lua_pushboolean(L, false);
        return 1;
    }
    SDOpScope sdLock(fs);

    lua_pushboolean(L, fs->mkdir(adjustedPath));
    return 1;
}

// @lua ez.storage.rmdir(path) -> boolean
// @brief Remove empty directory
// @description Removes an empty directory. The directory must be empty - remove
// all files and subdirectories first. Returns false if directory is not empty,
// doesn't exist, or couldn't be removed.
// @param path Directory path to remove (prefix /sd/ for SD card)
// @return true if directory was removed
// @example
// -- Remove directory contents first, then the directory
// for _, file in ipairs(ez.storage.list_dir("/sd/temp")) do
//     ez.storage.remove("/sd/temp/" .. file.name)
// end
// ez.storage.rmdir("/sd/temp")
// @end
LUA_FUNCTION(l_storage_rmdir) {
    LUA_CHECK_ARGC(L, 1);
    const char* path = checkStoragePath(L, 1);

    const char* adjustedPath;
    fs::FS* fs = getFS(path, &adjustedPath);
    if (!fs) {
        lua_pushboolean(L, false);
        return 1;
    }
    SDOpScope sdLock(fs);

    lua_pushboolean(L, fs->rmdir(adjustedPath));
    return 1;
}

// @lua ez.storage.list_dir(path) -> table
// @brief List directory contents
// @description Returns an array of all files and subdirectories in the given
// directory. Each entry is a table with name (string), is_dir (boolean), and
// size (integer, 0 for directories).
// @param path Directory path (default "/", prefix /sd/ for SD card)
// @return Array of tables with name, is_dir, size fields
// @example
// local files = ez.storage.list_dir("/sd/music")
// for _, file in ipairs(files) do
//     if file.is_dir then
//         print("[DIR]", file.name)
//     else
//         print(file.name, file.size, "bytes")
//     end
// end
// @end
// Helper to add a directory entry to the Lua table on the stack
static void addDirEntry(lua_State* L, int& idx, const char* name, bool isDir, size_t size, bool isEmbedded = false) {
    lua_newtable(L);

    lua_pushstring(L, name);
    lua_setfield(L, -2, "name");

    lua_pushboolean(L, isDir);
    lua_setfield(L, -2, "is_dir");

    lua_pushinteger(L, size);
    lua_setfield(L, -2, "size");

    if (isEmbedded) {
        lua_pushboolean(L, true);
        lua_setfield(L, -2, "is_embedded");
    }

    lua_rawseti(L, -2, idx++);
}

// Helper to list embedded files/directories at a given path
static void listEmbeddedDir(lua_State* L, const char* dirPath, int& idx) {
    size_t dirLen = strlen(dirPath);
    size_t count = embedded_lua::get_script_count();

    // Track which subdirectories we've already added
    char seenDirs[32][64];
    int seenCount = 0;

    for (size_t i = 0; i < count; i++) {
        const char* fullPath = embedded_lua::get_script_path(i);
        if (!fullPath) continue;

        // Check if path starts with dirPath
        if (strncmp(fullPath, dirPath, dirLen) != 0) continue;

        // Get the part after dirPath
        const char* remainder = fullPath + dirLen;
        if (remainder[0] == '/') remainder++;  // Skip leading slash
        if (remainder[0] == '\0') continue;    // Exact match, not a child

        // Check if it's a direct child or in a subdirectory
        const char* slash = strchr(remainder, '/');
        if (slash) {
            // It's in a subdirectory - extract dir name
            size_t nameLen = slash - remainder;
            if (nameLen >= 64) continue;

            char dirName[64];
            strncpy(dirName, remainder, nameLen);
            dirName[nameLen] = '\0';

            // Check if we've already added this directory
            bool seen = false;
            for (int j = 0; j < seenCount; j++) {
                if (strcmp(seenDirs[j], dirName) == 0) {
                    seen = true;
                    break;
                }
            }
            if (!seen && seenCount < 32) {
                strcpy(seenDirs[seenCount++], dirName);
                addDirEntry(L, idx, dirName, true, 0, true);
            }
        } else {
            // It's a direct file
            addDirEntry(L, idx, remainder, false, embedded_lua::get_script_size(i), true);
        }
    }
}

LUA_FUNCTION(l_storage_list_dir) {
    const char* path = lua_gettop(L) >= 1 ? checkStoragePath(L, 1) : "/";

    const char* adjustedPath;
    FSType fsType = getFSType(path, &adjustedPath);

    lua_newtable(L);
    int idx = 1;

    // Handle virtual root - show mount points
    if (fsType == FSType::VIRTUAL_ROOT) {
        // Always show /sd and /fs mount points
        addDirEntry(L, idx, "sd", true, 0);
        addDirEntry(L, idx, "fs", true, 0);
        addDirEntry(L, idx, "img", true, 0);
        return 1;
    }

    // Handle embedded filesystem (/img/ maps to /scripts/ in embedded)
    if (fsType == FSType::EMBEDDED) {
        // Map /img/... to /scripts/... for embedded lookup
        char embeddedPath[256];
        if (strcmp(adjustedPath, "/") == 0) {
            // Root of /img/ shows contents of /scripts/
            strcpy(embeddedPath, "/scripts");
        } else {
            // /img/ui/screens -> /scripts/ui/screens
            snprintf(embeddedPath, sizeof(embeddedPath), "/scripts%s", adjustedPath);
        }
        listEmbeddedDir(L, embeddedPath, idx);
        return 1;
    }

    // Handle invalid paths
    if (fsType == FSType::INVALID) {
        return 1;  // Return empty table
    }

    // Handle SD card
    if (fsType == FSType::SD_CARD) {
        if (!initSD()) {
            return 1;
        }
        SDOpScope sdLock(&SD);
        File dir = SD.open(adjustedPath);
        if (!dir || !dir.isDirectory()) {
            return 1;
        }

        File entry = dir.openNextFile();
        while (entry) {
            addDirEntry(L, idx, entry.name(), entry.isDirectory(), entry.size());
            entry = dir.openNextFile();
        }
        dir.close();
        return 1;
    }

    // Handle LittleFS
    if (fsType == FSType::LITTLEFS) {
        File dir = LittleFS.open(adjustedPath);
        if (!dir || !dir.isDirectory()) {
            return 1;
        }

        File entry = dir.openNextFile();
        while (entry) {
            addDirEntry(L, idx, entry.name(), entry.isDirectory(), entry.size());
            entry = dir.openNextFile();
        }
        dir.close();
        return 1;
    }

    return 1;
}

// @lua ez.storage.get_pref(key, default) -> string
// @brief Get preference value
// @description Retrieves a stored preference value from non-volatile storage (NVS).
// Preferences persist across reboots and are faster to access than files. Use for
// settings, calibration values, and other small key-value data.
// @param key Preference key (max 15 chars)
// @param default Default value if key not found (optional)
// @return Stored value as string, or default/nil if not found
// @example
// local brightness = ez.storage.get_pref("brightness", "200")
// local volume = ez.storage.get_pref("volume", "80")
// @end
LUA_FUNCTION(l_storage_get_pref) {
    LUA_CHECK_ARGC_RANGE(L, 1, 2);
    const char* key = luaL_checkstring(L, 1);

    ensurePrefs();

    if (!prefs.isKey(key)) {
        if (lua_gettop(L) >= 2) {
            lua_pushvalue(L, 2);  // Return default
        } else {
            lua_pushnil(L);
        }
        return 1;
    }

    // Get the type of the stored preference and read accordingly.
    // Picking the right getter matters: each NVS type has its own call
    // (e.g. getInt only reads PT_I32), and calling the wrong one
    // silently returns the default. Most notably, Preferences.putBool
    // uses nvs_set_i8 under the hood, so a stored bool is PT_I8 — not
    // PT_U8, and not a dedicated bool type.
    PreferenceType type = prefs.getType(key);
    switch (type) {
        case PT_I8:
            lua_pushinteger(L, prefs.getChar(key, 0));
            break;
        case PT_U8:
            lua_pushinteger(L, prefs.getUChar(key, 0));
            break;
        case PT_I16:
            lua_pushinteger(L, prefs.getShort(key, 0));
            break;
        case PT_U16:
            lua_pushinteger(L, prefs.getUShort(key, 0));
            break;
        case PT_I32:
            lua_pushinteger(L, prefs.getInt(key, 0));
            break;
        case PT_U32:
            lua_pushinteger(L, prefs.getUInt(key, 0));
            break;
        case PT_I64:
            lua_pushinteger(L, (lua_Integer)prefs.getLong64(key, 0));
            break;
        case PT_U64:
            lua_pushinteger(L, (lua_Integer)prefs.getULong64(key, 0));
            break;
        case PT_STR:
            lua_pushstring(L, prefs.getString(key, "").c_str());
            break;
        case PT_BLOB:
            // For blobs, try to read as string
            lua_pushstring(L, prefs.getString(key, "").c_str());
            break;
        default:
            // Unknown type — fall back to bool read and push as bool.
            lua_pushboolean(L, prefs.getBool(key, false));
            break;
    }
    return 1;
}

// @lua ez.storage.set_pref(key, value) -> boolean
// @brief Set preference value
// @description Stores a value in non-volatile storage (NVS). Values persist across
// reboots. Supports strings, integers, floats, and booleans. The key length is
// limited to 15 characters.
// @param key Preference key (max 15 chars)
// @param value Value to store (string, number, or boolean)
// @return true if saved successfully
// @example
// ez.storage.set_pref("brightness", 200)
// ez.storage.set_pref("username", "Alice")
// ez.storage.set_pref("gps_enabled", true)
// @end
LUA_FUNCTION(l_storage_set_pref) {
    LUA_CHECK_ARGC(L, 2);
    const char* key = luaL_checkstring(L, 1);

    // NVS caps key names at 15 chars (NVS_KEY_NAME_MAX_SIZE - 1).
    // Anything longer is rejected by nvs_set_*, but Arduino's
    // Preferences library swallows the error and returns 0, so the
    // setter looks like it worked while the value silently drops on
    // the floor. We've been bitten by this twice (ui_sounds_enabled,
    // display_brightness); fail loud here instead.
    if (strlen(key) > 15) {
        Serial.printf("[Storage] set_pref(\"%s\"): key too long for NVS "
                      "(%u chars, max 15) -- value will not persist\n",
                      key, (unsigned)strlen(key));
        lua_pushboolean(L, false);
        return 1;
    }

    ensurePrefs();

    bool ok = false;
    // Dispatch on the value's actual Lua type, not on the convertible-to
    // type: lua_isnumber("1") and lua_isstring(1) are both true, which
    // used to route a string "1" into putFloat() — stored as a blob,
    // then read back as an empty string. Using lua_type pins us to what
    // the caller actually passed.
    int t = lua_type(L, 2);
    if (t == LUA_TBOOLEAN) {
        ok = prefs.putBool(key, lua_toboolean(L, 2)) > 0;
    } else if (t == LUA_TNUMBER) {
        if (lua_isinteger(L, 2)) {
            ok = prefs.putInt(key, lua_tointeger(L, 2)) > 0;
        } else {
            ok = prefs.putFloat(key, lua_tonumber(L, 2)) > 0;
        }
    } else if (t == LUA_TSTRING) {
        ok = prefs.putString(key, lua_tostring(L, 2)) > 0;
    } else {
        // Nil / tables / userdata — coerce to a string representation.
        ok = prefs.putString(key, luaL_tolstring(L, 2, nullptr)) > 0;
        lua_pop(L, 1);
    }

    lua_pushboolean(L, ok);
    return 1;
}

// @lua ez.storage.remove_pref(key) -> boolean
// @brief Remove a preference
// @description Deletes a single preference from non-volatile storage. Use
// clear_prefs() to remove all preferences at once.
// @param key Preference key to remove
// @return true if preference was removed
// @example
// ez.storage.remove_pref("old_setting")
// @end
LUA_FUNCTION(l_storage_remove_pref) {
    LUA_CHECK_ARGC(L, 1);
    const char* key = luaL_checkstring(L, 1);

    ensurePrefs();
    lua_pushboolean(L, prefs.remove(key));
    return 1;
}

// @lua ez.storage.clear_prefs() -> boolean
// @brief Clear all preferences
// @description Removes all stored preferences from non-volatile storage. Use with
// caution - this resets all settings to defaults. Useful for factory reset
// functionality.
// @return true if all preferences were cleared
// @example
// -- Factory reset
// ez.storage.clear_prefs()
// print("All settings reset to defaults")
// @end
LUA_FUNCTION(l_storage_clear_prefs) {
    ensurePrefs();
    lua_pushboolean(L, prefs.clear());
    return 1;
}

// @lua ez.storage.list_prefs() -> table
// @brief Enumerate every pref in the lua_storage namespace
// @description Returns an array of { key = "...", type = "bool" | "int" |
// "string" | "float" | "blob" } for every key currently stored in NVS
// under the Lua prefs namespace. Used by the developer prefs editor
// to show all keys — including ones not declared in the system-prefs
// registry.
// @return Array of {key, type} tables
// @end
LUA_FUNCTION(l_storage_list_prefs) {
    ensurePrefs();
    lua_newtable(L);
    int index = 0;

    // The ESP32 Preferences library opens NVS in the "nvs" partition
    // and its own namespace (here "lua_storage"). ESP-IDF 5 returns the
    // iterator through an out-param and nvs_entry_next() advances it in
    // place; it must be released even after a partial walk.
    nvs_iterator_t it = nullptr;
    esp_err_t res = nvs_entry_find("nvs", "lua_storage", NVS_TYPE_ANY, &it);
    while (res == ESP_OK && it != nullptr) {
        nvs_entry_info_t info;
        nvs_entry_info(it, &info);

        // Report the exact NVS storage type so the editor can pick a
        // matching setter and display accurate metadata. Booleans are
        // stored as int8 by Preferences.putBool — the editor treats
        // int8/uint8 as bool-ish (0/non-zero) when it makes sense, but
        // the type label itself stays honest about what's on disk.
        const char* typeStr = "unknown";
        switch (info.type) {
            case NVS_TYPE_I8:     typeStr = "int8";   break;
            case NVS_TYPE_U8:     typeStr = "uint8";  break;
            case NVS_TYPE_I16:    typeStr = "int16";  break;
            case NVS_TYPE_U16:    typeStr = "uint16"; break;
            case NVS_TYPE_I32:    typeStr = "int32";  break;
            case NVS_TYPE_U32:    typeStr = "uint32"; break;
            case NVS_TYPE_I64:    typeStr = "int64";  break;
            case NVS_TYPE_U64:    typeStr = "uint64"; break;
            case NVS_TYPE_STR:    typeStr = "string"; break;
            case NVS_TYPE_BLOB:   typeStr = "blob";   break;
            default:              typeStr = "unknown"; break;
        }

        lua_newtable(L);
        lua_pushstring(L, info.key);
        lua_setfield(L, -2, "key");
        lua_pushstring(L, typeStr);
        lua_setfield(L, -2, "type");
        lua_rawseti(L, -2, ++index);

        res = nvs_entry_next(&it);
    }
    nvs_release_iterator(it);  // Safe on NULL
    return 1;
}

// @lua ez.storage.is_sd_available() -> boolean
// @brief Check if SD card is mounted
// @description Checks if an SD card is inserted and accessible. The SD card is
// initialized on first access. Use this before attempting SD card operations
// to provide better error messages.
// @return true if SD card is available and mounted
// @example
// if ez.storage.is_sd_available() then
//     print("SD card ready")
// else
//     print("Please insert SD card")
// end
// @end
LUA_FUNCTION(l_storage_is_sd_available) {
    lua_pushboolean(L, initSD());
    return 1;
}

// @lua ez.storage.format_sd(force?) -> boolean, string
// @brief Format an SD card that has no readable filesystem
// @description Creates a FAT filesystem (FAT32 on cards over 2 GB) on a
// card that FatFs cannot mount -- a blank card, an exFAT card, or one with
// a corrupted boot sector -- and mounts it at /sd. A card that already
// mounts is never touched: the call returns false with "already
// formatted". Pass force=true to reformat a readable card anyway (remote
// tool / recovery only; erases the card). The call blocks for up to a
// minute on large cards. Everything on the card is lost.
// @param force Optional; true reformats even a readable card
// @return true on success; false and a reason ("already formatted",
// "no card or format failed") otherwise
// @example
// local ok, err = ez.storage.format_sd()
// if not ok then print("format: " .. err) end
// @end
LUA_FUNCTION(l_storage_format_sd) {
    bool force = lua_toboolean(L, 1);
    switch (SDManager::formatUnreadable(force)) {
        case SDManager::FormatResult::Formatted:
            lua_pushboolean(L, true);
            return 1;
        case SDManager::FormatResult::AlreadyReadable:
            lua_pushboolean(L, false);
            lua_pushstring(L, "already formatted");
            return 2;
        default:
            lua_pushboolean(L, false);
            lua_pushstring(L, "no card or format failed");
            return 2;
    }
}

// @lua ez.storage.get_sd_info() -> table
// @brief Get SD card info
// @description Returns information about the SD card including capacity, used
// space, and card type. Returns nil if SD card is not available.
// @return Table with total_bytes, used_bytes, free_bytes, card_type, card_bytes (raw card capacity), or nil
// @example
// local info = ez.storage.get_sd_info()
// if info then
//     local free_mb = info.free_bytes / (1024 * 1024)
//     print(string.format("SD card: %.1f MB free", free_mb))
// end
// @end
LUA_FUNCTION(l_storage_get_sd_info) {
    if (!initSD()) {
        lua_pushnil(L);
        return 1;
    }
    SDOpScope sdLock(&SD);

    lua_newtable(L);

    pushBytes(L, SD.totalBytes());
    lua_setfield(L, -2, "total_bytes");

    pushBytes(L, SD.usedBytes());
    lua_setfield(L, -2, "used_bytes");

    pushBytes(L, SD.totalBytes() - SD.usedBytes());
    lua_setfield(L, -2, "free_bytes");

    lua_pushinteger(L, SD.cardType());
    lua_setfield(L, -2, "card_type");

    // Raw card capacity, independent of the filesystem on it.
    pushBytes(L, SD.cardSize());
    lua_setfield(L, -2, "card_bytes");

    return 1;
}

// @lua ez.storage.get_flash_info() -> table
// @brief Get flash storage info
// @description Returns information about the LittleFS flash filesystem. This is
// the internal storage used for scripts, configuration, and small data files.
// Typically a few megabytes, shared with the firmware.
// @return Table with total_bytes, used_bytes, free_bytes
// @example
// local info = ez.storage.get_flash_info()
// local free_kb = info.free_bytes / 1024
// print(string.format("Flash: %.1f KB free", free_kb))
// @end
LUA_FUNCTION(l_storage_get_flash_info) {
    lua_newtable(L);

    lua_pushinteger(L, LittleFS.totalBytes());
    lua_setfield(L, -2, "total_bytes");

    lua_pushinteger(L, LittleFS.usedBytes());
    lua_setfield(L, -2, "used_bytes");

    lua_pushinteger(L, LittleFS.totalBytes() - LittleFS.usedBytes());
    lua_setfield(L, -2, "free_bytes");

    return 1;
}

// Helper: Convert Lua value to JSON
static void luaToJson(lua_State* L, int idx, JsonVariant json);
static void luaTableToJson(lua_State* L, int idx, JsonVariant json) {
    // Check if array or object by looking at keys
    bool isArray = true;
    lua_Integer maxIdx = 0;

    lua_pushnil(L);
    while (lua_next(L, idx) != 0) {
        if (lua_type(L, -2) != LUA_TNUMBER || !lua_isinteger(L, -2)) {
            isArray = false;
            lua_pop(L, 2);
            break;
        }
        lua_Integer i = lua_tointeger(L, -2);
        if (i > maxIdx) maxIdx = i;
        lua_pop(L, 1);
    }

    if (isArray && maxIdx > 0) {
        JsonArray arr = json.to<JsonArray>();
        for (lua_Integer i = 1; i <= maxIdx; i++) {
            lua_rawgeti(L, idx, i);
            JsonVariant elem = arr.add<JsonVariant>();
            luaToJson(L, lua_gettop(L), elem);
            lua_pop(L, 1);
        }
    } else {
        JsonObject obj = json.to<JsonObject>();
        lua_pushnil(L);
        while (lua_next(L, idx) != 0) {
            const char* key = lua_tostring(L, -2);
            if (key) {
                JsonVariant val = obj[key].to<JsonVariant>();
                luaToJson(L, lua_gettop(L), val);
            }
            lua_pop(L, 1);
        }
    }
}

static void luaToJson(lua_State* L, int idx, JsonVariant json) {
    int absIdx = lua_absindex(L, idx);
    switch (lua_type(L, absIdx)) {
        case LUA_TNIL:
            json.set(nullptr);
            break;
        case LUA_TBOOLEAN:
            json.set(lua_toboolean(L, absIdx) != 0);
            break;
        case LUA_TNUMBER:
            if (lua_isinteger(L, absIdx)) {
                json.set(lua_tointeger(L, absIdx));
            } else {
                json.set(lua_tonumber(L, absIdx));
            }
            break;
        case LUA_TSTRING:
            json.set(lua_tostring(L, absIdx));
            break;
        case LUA_TTABLE:
            luaTableToJson(L, absIdx, json);
            break;
        default:
            json.set(nullptr);
            break;
    }
}

// Helper: Convert JSON to Lua value
static void jsonToLua(lua_State* L, JsonVariantConst json) {
    if (json.isNull()) {
        lua_pushnil(L);
    } else if (json.is<bool>()) {
        lua_pushboolean(L, json.as<bool>());
    } else if (json.is<long long>()) {
        lua_pushinteger(L, json.as<long long>());
    } else if (json.is<double>()) {
        lua_pushnumber(L, json.as<double>());
    } else if (json.is<const char*>()) {
        lua_pushstring(L, json.as<const char*>());
    } else if (json.is<JsonArrayConst>()) {
        JsonArrayConst arr = json.as<JsonArrayConst>();
        lua_createtable(L, arr.size(), 0);
        int i = 1;
        for (JsonVariantConst elem : arr) {
            jsonToLua(L, elem);
            lua_rawseti(L, -2, i++);
        }
    } else if (json.is<JsonObjectConst>()) {
        JsonObjectConst obj = json.as<JsonObjectConst>();
        lua_createtable(L, 0, obj.size());
        for (JsonPairConst kv : obj) {
            jsonToLua(L, kv.value());
            lua_setfield(L, -2, kv.key().c_str());
        }
    } else {
        lua_pushnil(L);
    }
}

// @lua ez.storage.json_encode(value) -> string
// @brief Encode Lua value to JSON string
// @description Converts a Lua value to a JSON string. Supports tables (converted
// to arrays or objects), strings, numbers, booleans, and nil. Nested tables are
// supported. Useful for saving configuration or sending data over network.
// @param value Lua table, string, number, boolean, or nil
// @return JSON string
// @example
// local data = {
//     name = "Alice",
//     scores = {95, 87, 92},
//     settings = {sound = true, level = 5}
// }
// local json = ez.storage.json_encode(data)
// ez.storage.write_file("/save.json", json)
// @end
LUA_FUNCTION(l_storage_json_encode) {
    LUA_CHECK_ARGC(L, 1);

    JsonDocument doc;
    JsonVariant root = doc.to<JsonVariant>();
    luaToJson(L, 1, root);

    String output;
    serializeJson(doc, output);
    lua_pushstring(L, output.c_str());
    return 1;
}

// @lua ez.storage.json_decode(json_string) -> value
// @brief Decode JSON string to Lua value
// @description Parses a JSON string and returns the corresponding Lua value.
// JSON objects become Lua tables, arrays become indexed tables, and primitives
// become their Lua equivalents. Returns nil with error message on parse failure.
// @param json_string JSON string to parse
// @return Lua value (table, string, number, boolean, or nil), or nil with error
// @example
// local json = ez.storage.read_file("/config.json")
// local config, err = ez.storage.json_decode(json)
// if config then
//     print("Username:", config.username)
// else
//     print("Parse error:", err)
// end
// @end
LUA_FUNCTION(l_storage_json_decode) {
    LUA_CHECK_ARGC(L, 1);
    const char* json = luaL_checkstring(L, 1);

    JsonDocument doc;
    DeserializationError err = deserializeJson(doc, json);

    if (err) {
        lua_pushnil(L);
        lua_pushstring(L, err.c_str());
        return 2;
    }

    jsonToLua(L, doc.as<JsonVariantConst>());
    return 1;
}

// @lua ez.storage.copy_file(src, dst) -> boolean
// @brief Copy a file from source to destination
// @description Copies a file from source to destination. Can copy between different
// filesystems (e.g., from LittleFS to SD card or vice versa). The destination file
// is overwritten if it exists. Uses 512-byte chunks to minimize memory usage.
// @param src Source file path (prefix /sd/ for SD card)
// @param dst Destination file path (prefix /sd/ for SD card)
// @return true if copy was successful
// @example
// -- Backup config to SD card
// ez.storage.copy_file("/config.json", "/sd/backup/config.json")
// -- Copy from SD to flash
// ez.storage.copy_file("/sd/assets/image.bin", "/cache/image.bin")
// @end
LUA_FUNCTION(l_storage_copy_file) {
    LUA_CHECK_ARGC(L, 2);
    const char* src = checkStoragePath(L, 1);
    const char* dst = checkStoragePath(L, 2);

    const char* srcPath;
    const char* dstPath;
    fs::FS* srcFs = getFS(src, &srcPath);
    fs::FS* dstFs = getFS(dst, &dstPath);

    if (!srcFs || !dstFs) {
        lua_pushboolean(L, false);
        return 1;
    }
    // Lock if either side is SD. The recursive mutex makes the same
    // scope cheap if both sides are SD.
    SDOpScope srcLock(srcFs);
    SDOpScope dstLock(dstFs);

    File srcFile = openWithRetry(srcFs, srcPath, "r");
    if (!srcFile) {
        lua_pushboolean(L, false);
        return 1;
    }

    File dstFile = openWithRetry(dstFs, dstPath, "w");
    if (!dstFile) {
        srcFile.close();
        lua_pushboolean(L, false);
        return 1;
    }

    // Copy in chunks
    uint8_t buffer[512];
    size_t bytesRead;
    bool success = true;

    while ((bytesRead = srcFile.read(buffer, sizeof(buffer))) > 0) {
        if (dstFile.write(buffer, bytesRead) != bytesRead) {
            success = false;
            break;
        }
    }

    srcFile.close();
    dstFile.close();

    lua_pushboolean(L, success);
    return 1;
}

// @lua ez.storage.get_free_space(path) -> integer
// @brief Get free space on filesystem in bytes
// @description Returns the available free space on the specified filesystem.
// Use before writing large files to ensure sufficient space. Returns 0 if the
// filesystem is not available.
// @param path Path to check ("/sd/" for SD card, otherwise LittleFS), default "/sd/"
// @return Free space in bytes, or 0 on error
// @example
// local sd_free = ez.storage.get_free_space("/sd/")
// local flash_free = ez.storage.get_free_space("/")
// print(string.format("SD: %d MB, Flash: %d KB free",
//     sd_free / (1024*1024), flash_free / 1024))
// @end
LUA_FUNCTION(l_storage_get_free_space) {
    const char* path = luaL_optstring(L, 1, "/sd/");

    if (strncmp(path, "/sd/", 4) == 0 || strcmp(path, "/sd") == 0) {
        if (!initSD()) {
            lua_pushinteger(L, 0);
            return 1;
        }
        SDOpScope sdLock(&SD);
        uint64_t freeSpace = SD.totalBytes() - SD.usedBytes();
        pushBytes(L, freeSpace);
    } else {
        size_t totalBytes = LittleFS.totalBytes();
        size_t usedBytes = LittleFS.usedBytes();
        lua_pushinteger(L, (lua_Integer)(totalBytes - usedBytes));
    }
    return 1;
}

// @lua ez.storage.list_embedded(prefix) -> table
// @brief List embedded script paths
// @description Returns a list of all embedded Lua scripts. These are scripts
// compiled into the firmware and cannot be modified. Optionally filter by prefix
// to list only scripts in a subdirectory (e.g., "/scripts/ui/screens").
// @param prefix Optional path prefix filter (default: list all)
// @return Array of tables with path, size, and is_embedded fields
// @example
// local scripts = ez.storage.list_embedded("/scripts/ui/screens")
// for _, script in ipairs(scripts) do
//     print(script.path, script.size, "bytes")
// end
// @end
LUA_FUNCTION(l_storage_list_embedded) {
    const char* prefix = luaL_optstring(L, 1, "");
    size_t prefixLen = strlen(prefix);

    lua_newtable(L);
    int idx = 1;

    size_t count = embedded_lua::get_script_count();
    for (size_t i = 0; i < count; i++) {
        const char* path = embedded_lua::get_script_path(i);
        if (!path) continue;

        // Filter by prefix if provided
        if (prefixLen > 0 && strncmp(path, prefix, prefixLen) != 0) {
            continue;
        }

        lua_newtable(L);

        lua_pushstring(L, path);
        lua_setfield(L, -2, "path");

        lua_pushinteger(L, embedded_lua::get_script_size(i));
        lua_setfield(L, -2, "size");

        lua_pushboolean(L, true);
        lua_setfield(L, -2, "is_embedded");

        lua_rawseti(L, -2, idx++);
    }

    return 1;
}

// @lua ez.storage.read_embedded(path) -> string
// @brief Read embedded script content
// @description Reads the content of an embedded Lua script. These scripts are
// compiled into firmware and are read-only. Use list_embedded() to discover
// available embedded scripts.
// @param path Full path of the embedded script (e.g., "/scripts/boot.lua")
// @return Script content as string, or nil if not found
// @example
// local content = ez.storage.read_embedded("/scripts/boot.lua")
// if content then
//     print("Boot script is", #content, "bytes")
// end
// @end
LUA_FUNCTION(l_storage_read_embedded) {
    LUA_CHECK_ARGC(L, 1);
    const char* path = checkStoragePath(L, 1);

    size_t size = 0;
    const char* content = embedded_lua::get_script(path, &size);

    if (!content) {
        lua_pushnil(L);
        return 1;
    }

    lua_pushlstring(L, content, size);
    return 1;
}

// @lua ez.storage.is_embedded(path) -> boolean
// @brief Check if a path is an embedded script
// @description Returns true if the given path corresponds to an embedded Lua script.
// Useful for determining if a file is read-only (embedded) or editable (on SD/flash).
// @param path Path to check
// @return true if path is an embedded script
// @example
// if ez.storage.is_embedded("/scripts/boot.lua") then
//     print("This is a read-only embedded script")
// end
// @end
LUA_FUNCTION(l_storage_is_embedded) {
    LUA_CHECK_ARGC(L, 1);
    const char* path = checkStoragePath(L, 1);

    const char* content = embedded_lua::get_script(path, nullptr);
    lua_pushboolean(L, content != nullptr);
    return 1;
}

// Function table for ez.storage
static const luaL_Reg storage_funcs[] = {
    {"read_file",        l_storage_read_file},
    {"read_bytes",       l_storage_read_bytes},
    {"async_read_bytes", AsyncIO::l_async_read_bytes},
    {"file_size",        l_storage_file_size},
    {"write_file",      l_storage_write_file},
    {"append_file",     l_storage_append_file},
    {"write_at",        l_storage_write_at},
    {"exists",          l_storage_exists},
    {"remove",          l_storage_remove},
    {"rename",          l_storage_rename},
    {"mkdir",           l_storage_mkdir},
    {"list_prefs",      l_storage_list_prefs},
    {"rmdir",           l_storage_rmdir},
    {"list_dir",        l_storage_list_dir},
    {"get_pref",        l_storage_get_pref},
    {"set_pref",        l_storage_set_pref},
    {"remove_pref",     l_storage_remove_pref},
    {"clear_prefs",     l_storage_clear_prefs},
    {"is_sd_available", l_storage_is_sd_available},
    {"get_sd_info",     l_storage_get_sd_info},
    {"format_sd",       l_storage_format_sd},
    {"get_flash_info",  l_storage_get_flash_info},
    {"json_encode",     l_storage_json_encode},
    {"json_decode",     l_storage_json_decode},
    {"copy_file",       l_storage_copy_file},
    {"get_free_space",  l_storage_get_free_space},
    // Embedded script functions
    {"list_embedded",   l_storage_list_embedded},
    {"read_embedded",   l_storage_read_embedded},
    {"is_embedded",     l_storage_is_embedded},
    // Aliases for shorter names
    {"read",            l_storage_read_file},
    {"write",           l_storage_write_file},
    {nullptr, nullptr}
};

// Register the storage module
void registerStorageModule(lua_State* L) {
    lua_register_module(L, "storage", storage_funcs);
    Serial.println("[LuaRuntime] Registered ez.storage");
}
