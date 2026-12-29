#include "async.h"
#include "lua_protect.h"
#include "embedded_scripts.h"
#include "../config.h"
#include "../util/rle.h"
#include "../util/log.h"
#include "../loop_pacer.h"
#include <esp_task_wdt.h>
#include "../hardware/sd_manager.h"
#include "../util/fs_reserve.h"
#include <Arduino.h>
#include <SD.h>
#include <LittleFS.h>
#include <ArduinoJson.h>

// mbedTLS for crypto
#include "../util/ez_crypto.h"

// Queue sizes
constexpr size_t QUEUE_SIZE = 8;
// Max file size for async read (512KB)
constexpr size_t MAX_FILE_SIZE = 512 * 1024;
// AES block size
constexpr size_t AES_BLOCK_SIZE = 16;

// Helper to determine which filesystem to use based on path
// Mount points: /sd/ = SD card, /fs/ = LittleFS, /img/ = embedded (not handled here)
static fs::FS* getFS(const char* path, const char** adjustedPath) {
    if (strncmp(path, "/sd/", 4) == 0) {
        *adjustedPath = path + 3;  // Skip "/sd" prefix, keep leading "/"
        return &SD;
    }
    if (strncmp(path, "/fs/", 4) == 0) {
        *adjustedPath = path + 3;  // Skip "/fs" prefix, keep leading "/"
        return &LittleFS;
    }
    // Legacy paths without mount prefix go to LittleFS
    *adjustedPath = path;
    return &LittleFS;
}

// Path rules shared with ez.storage (storage_bindings.cpp): no embedded
// NUL, no ".." component (either separator), and short enough to fit the
// request without truncation (a cut path names a different file).
// Returns nullptr for a path that breaks a rule.
constexpr size_t kAsyncMaxPath = 128;  // AsyncIO::MAX_PATH (private)
static const char* checkAsyncPath(lua_State* L, int arg) {
    size_t len = 0;
    const char* path = luaL_checklstring(L, arg, &len);
    if (len == 0 || len >= kAsyncMaxPath || memchr(path, '\0', len)) return nullptr;
    for (const char* start = path; *start;) {
        const char* end = start;
        while (*end && *end != '/' && *end != '\\') ++end;
        if (end - start == 2 && start[0] == '.' && start[1] == '.') return nullptr;
        start = *end ? end + 1 : end;
    }
    return path;
}

AsyncIO& AsyncIO::instance() {
    static AsyncIO inst;
    return inst;
}

// X25519 handler installed by main.cpp after mesh init. Stored as a
// static so the worker task can read it without holding a reference to
// the AsyncIO instance. The assignment happens once on Core 1 before
// the worker ever pulls an X25519_SHARED_SECRET request, so a simple
// std::function assignment is safe without synchronisation.
static AsyncIO::X25519Handler s_x25519_handler;

void AsyncIO::setX25519Handler(X25519Handler handler) {
    s_x25519_handler = std::move(handler);
}

// HTTP processor installed by http_bindings::registerBindings(). Same
// thread-safety story as the X25519 handler -- written once on Core 1
// at boot, read on Core 0 by the worker.
static AsyncIO::HttpProcessor s_http_processor = nullptr;

void AsyncIO::setHttpProcessor(HttpProcessor fn) {
    s_http_processor = fn;
}

bool AsyncIO::queueHttpRequest(void* requestPtr, int coroRef) {
    if (!_requestQueue) return false;
    Request req = {};
    req.type = OpType::HTTP_FETCH;
    req.coroRef = coroRef;
    req.data = (uint8_t*)requestPtr;
    return xQueueSend(_requestQueue, &req, 0) == pdTRUE;
}

bool AsyncIO::init(lua_State* L) {
    _mainState = L;

    _requestQueue = xQueueCreate(QUEUE_SIZE, sizeof(Request));
    _resultQueue = xQueueCreate(QUEUE_SIZE, sizeof(Result));

    if (!_requestQueue || !_resultQueue) {
        LOG("AsyncIO", "Failed to create queues");
        return false;
    }

    // Worker task on Core 0 (Lua runs on Core 1).
    //
    // 8 KiB stack: trimmed from 12 KiB after profiling showed all
    // heavy lifting (AES/HMAC/RLE/file buffers) heap-allocates.
    // Stack high-water in steady state stays well under 4 KiB even
    // through the now-merged HTTP fetch path (parsing buffers are
    // short, String character storage is heap-side, WiFiClient call
    // frames are shallow).
    //
    // Trimming 4 KiB matters: internal DRAM is the system's tightest
    // resource, every KiB freed leaves more room for WiFi rx/tx
    // buffers, LCD DMA descriptors, audio I2S DMA, and the two cores'
    // FreeRTOS overhead.
    BaseType_t res = xTaskCreatePinnedToCore(
        workerTask, "async_io", 8192, this, 1, &_workerTask, 0
    );

    if (res != pdPASS) {
        LOG("AsyncIO", "Failed to create worker task");
        return false;
    }

    LOG("AsyncIO", "Initialized - worker on Core 0");
    return true;
}

// =============================================================================
// Helper Functions (run on worker task)
// =============================================================================

uint8_t* AsyncIO::rleDecompress(const uint8_t* data, size_t len, size_t* outLen) {
    return decodeRle(data, len, outLen);
}

// Decompress RLE data and convert to RGB565
// Two-step: decompress RLE first, then convert 3-bit indexed to RGB565
// Output: 256*256*2 = 131072 bytes for a full map tile
uint16_t* AsyncIO::rleDecompressToRgb565(const uint8_t* data, size_t len,
                                          const uint16_t* palette, size_t* outLen) {
    // Step 1: Decompress RLE to get indexed data
    size_t indexedLen;
    uint8_t* indexed = rleDecompress(data, len, &indexedLen);
    if (!indexed) {
        LOG("AsyncIO", "RLE decompress failed in RGB565");
        *outLen = 0;
        return nullptr;
    }

    // Expected size for 256x256 tile with 3-bit indexed (8 pixels per 3 bytes)
    constexpr size_t EXPECTED_INDEXED = 256 * 256 * 3 / 8;  // 24576 bytes
    if (indexedLen < EXPECTED_INDEXED) {
        LOG("AsyncIO", "Indexed data too short: %d < %d", indexedLen, EXPECTED_INDEXED);
        free(indexed);
        *outLen = 0;
        return nullptr;
    }

    // Step 2: Allocate RGB565 output buffer
    constexpr size_t TILE_PIXELS = 256 * 256;
    constexpr size_t RGB565_SIZE = TILE_PIXELS * sizeof(uint16_t);

    uint16_t* output = (uint16_t*)ps_malloc(RGB565_SIZE);
    if (!output) {
        output = (uint16_t*)malloc(RGB565_SIZE);
    }
    if (!output) {
        LOG("AsyncIO", "RGB565 buffer alloc failed");
        free(indexed);
        *outLen = 0;
        return nullptr;
    }

    // Step 3: Convert 3-bit indexed to RGB565
    // Process 8 pixels (3 bytes) at a time
    uint16_t* outPtr = output;
    const uint8_t* inPtr = indexed;
    size_t numGroups = TILE_PIXELS / 8;  // 8192 groups

    for (size_t g = 0; g < numGroups; g++) {
        uint8_t b0 = *inPtr++;
        uint8_t b1 = *inPtr++;
        uint8_t b2 = *inPtr++;

        // Unpack 8 pixels from 3 bytes
        *outPtr++ = palette[b0 & 0x07];
        *outPtr++ = palette[(b0 >> 3) & 0x07];
        *outPtr++ = palette[((b0 >> 6) & 0x03) | ((b1 & 0x01) << 2)];
        *outPtr++ = palette[(b1 >> 1) & 0x07];
        *outPtr++ = palette[(b1 >> 4) & 0x07];
        *outPtr++ = palette[((b1 >> 7) & 0x01) | ((b2 & 0x03) << 1)];
        *outPtr++ = palette[(b2 >> 2) & 0x07];
        *outPtr++ = palette[(b2 >> 5) & 0x07];
    }

    free(indexed);
    *outLen = RGB565_SIZE;
    return output;
}

uint8_t* AsyncIO::aesEncrypt(const uint8_t* key, size_t keyLen,
                             const uint8_t* data, size_t dataLen, size_t* outLen) {
    if (keyLen != 16) {
        *outLen = 0;
        return nullptr;
    }

    // Pad to block boundary
    size_t paddedLen = ((dataLen + AES_BLOCK_SIZE - 1) / AES_BLOCK_SIZE) * AES_BLOCK_SIZE;
    if (paddedLen == 0) paddedLen = AES_BLOCK_SIZE;

    uint8_t* padded = (uint8_t*)malloc(paddedLen);
    uint8_t* output = (uint8_t*)ps_malloc(paddedLen);
    if (!output) output = (uint8_t*)malloc(paddedLen);

    if (!padded || !output) {
        free(padded);
        free(output);
        *outLen = 0;
        return nullptr;
    }

    memset(padded, 0, paddedLen);
    memcpy(padded, data, dataLen);

    if (!ezcrypto::aes128EcbEncrypt(key, padded, output, paddedLen)) {
        free(padded);
        free(output);
        *outLen = 0;
        return nullptr;
    }
    free(padded);

    *outLen = paddedLen;
    return output;
}

uint8_t* AsyncIO::aesDecrypt(const uint8_t* key, size_t keyLen,
                             const uint8_t* data, size_t dataLen, size_t* outLen) {
    if (keyLen != 16 || dataLen == 0 || dataLen % AES_BLOCK_SIZE != 0) {
        *outLen = 0;
        return nullptr;
    }

    uint8_t* output = (uint8_t*)ps_malloc(dataLen);
    if (!output) output = (uint8_t*)malloc(dataLen);

    if (!output) {
        *outLen = 0;
        return nullptr;
    }

    if (!ezcrypto::aes128EcbDecrypt(key, data, output, dataLen)) {
        free(output);
        *outLen = 0;
        return nullptr;
    }

    *outLen = dataLen;
    return output;
}

uint8_t* AsyncIO::hmacSha256(const uint8_t* key, size_t keyLen,
                             const uint8_t* data, size_t dataLen) {
    uint8_t* mac = (uint8_t*)malloc(32);
    if (!mac) return nullptr;

    if (!ezcrypto::hmacSha256(key, keyLen, data, dataLen, mac)) {
        free(mac);
        return nullptr;
    }

    return mac;
}

// =============================================================================
// Worker Task
// =============================================================================

void AsyncIO::workerTask(void* param) {
    AsyncIO* self = static_cast<AsyncIO*>(param);
    Request req;

    while (true) {
        if (xQueueReceive(self->_requestQueue, &req, portMAX_DELAY) == pdTRUE) {
            self->_statsQueued++;  // count requests that actually entered
                                   // the worker. Skipping the per-Lua-call
                                   // xQueueSend sites avoids missing the
                                   // ones spread across storage_bindings.

            // A job can compute for seconds without blocking: a TLS
            // handshake with a P-384 certificate chain takes about 2 s at
            // 240 MHz and over 6 s at 80 MHz. This task outranks the idle
            // task of its core, which the task watchdog expects to run
            // every 5 s, so such a job used to reset the device whenever
            // the clock was low (panel off, or an idle Desktop). For the
            // length of a job the idle task is taken off the watchdog,
            // and the full clock is requested to get it done sooner.
            struct JobScope {
                TaskHandle_t idle = xTaskGetIdleTaskHandleForCore(xPortGetCoreID());
                bool unwatched = false;
                JobScope() {
                    loop_pacer::holdFast(true);
                    unwatched = idle && esp_task_wdt_delete(idle) == ESP_OK;
                }
                ~JobScope() {
                    if (unwatched) esp_task_wdt_add(idle);
                    loop_pacer::holdFast(false);
                }
            } jobScope;

            Result result;
            result.type = req.type;
            result.coroRef = req.coroRef;
            result.data = nullptr;
            result.len = 0;
            result.success = false;
            result.jsonString = nullptr;

            // Get the appropriate filesystem based on path
            const char* adjustedPath;
            fs::FS* fs = getFS(req.path, &adjustedPath);

            // SD ops on this Core 0 worker must serialise against the
            // Lua bindings on Core 1 -- otherwise a Core 1 remount can
            // tear FATFS state out from under our File handle here.
            // Non-FS ops (AES, HMAC, X25519, HTTP_FETCH) skip the lock
            // entirely; they don't touch SD. The conditional struct
            // construction with bool is awkward in C++ so we use a
            // pointer-or-null and an explicit destructor scope.
            const bool needSdLock = (fs == &SD);
            if (needSdLock) SDManager::lock();

            switch (req.type) {
                case OpType::READ: {
                    File f = SDManager::openWithRetry(fs, adjustedPath, FILE_READ);
                    if (f) {
                        size_t size = f.size();
                        if (size > 0 && size <= MAX_FILE_SIZE) {
                            result.data = (uint8_t*)ps_malloc(size);
                            if (!result.data) {
                                result.data = (uint8_t*)malloc(size);
                            }
                            if (result.data) {
                                result.len = f.read(result.data, size);
                                result.success = (result.len == size);
                                if (!result.success) {
                                    free(result.data);
                                    result.data = nullptr;
                                    result.len = 0;
                                }
                            }
                        }
                        f.close();
                    }
                    break;
                }

                case OpType::READ_BYTES: {
                    File f = SDManager::openWithRetry(fs, adjustedPath, FILE_READ);
                    if (f) {
                        size_t fileSize = f.size();
                        if (req.offset < fileSize && req.length > 0) {
                            size_t actualLen = req.length;
                            if (req.offset + actualLen > fileSize) {
                                actualLen = fileSize - req.offset;
                            }
                            result.data = (uint8_t*)ps_malloc(actualLen);
                            if (!result.data) {
                                result.data = (uint8_t*)malloc(actualLen);
                            }
                            if (result.data) {
                                f.seek(req.offset);
                                result.len = f.read(result.data, actualLen);
                                result.success = (result.len == actualLen);
                                if (!result.success) {
                                    free(result.data);
                                    result.data = nullptr;
                                    result.len = 0;
                                }
                            }
                        }
                        f.close();
                    }
                    break;
                }

                case OpType::WRITE: {
                    if (req.data && req.dataLen > 0) {
                        File f = SDManager::openWithRetry(fs, adjustedPath, FILE_WRITE);
                        if (f) {
                            size_t written = f.write(req.data, req.dataLen);
                            fs_reserve::noteWrite(fs, written);
                            result.success = (written == req.dataLen);
                            result.len = written;
                            f.close();
                        }
                        free(req.data);
                    }
                    break;
                }

                case OpType::WRITE_BYTES: {
                    if (req.data && req.dataLen > 0) {
                        // Open in read+write mode to preserve existing content
                        File f = SDManager::openWithRetry(fs, adjustedPath, "r+");
                        if (!f) {
                            // File doesn't exist, create it
                            f = SDManager::openWithRetry(fs, adjustedPath, FILE_WRITE);
                        }
                        if (f) {
                            f.seek(req.offset);
                            size_t written = f.write(req.data, req.dataLen);
                            fs_reserve::noteWrite(fs, written);
                            result.success = (written == req.dataLen);
                            result.len = written;
                            f.close();
                        }
                        free(req.data);
                    }
                    break;
                }

                case OpType::APPEND: {
                    if (req.data && req.dataLen > 0) {
                        File f = SDManager::openWithRetry(fs, adjustedPath, FILE_APPEND);
                        if (f) {
                            size_t written = f.write(req.data, req.dataLen);
                            fs_reserve::noteWrite(fs, written);
                            result.success = (written == req.dataLen);
                            result.len = written;
                            f.close();
                        }
                        free(req.data);
                    }
                    break;
                }

                case OpType::EXISTS: {
                    result.success = fs->exists(adjustedPath);
                    break;
                }

                case OpType::JSON_READ: {
                    File f = SDManager::openWithRetry(fs, adjustedPath, FILE_READ);
                    if (f) {
                        size_t size = f.size();
                        if (size > 0 && size <= MAX_JSON_DOC) {
                            char* content = (char*)malloc(size + 1);
                            if (content) {
                                size_t readLen = f.read((uint8_t*)content, size);
                                content[readLen] = '\0';
                                // Store raw JSON string - will be parsed in main thread
                                result.jsonString = content;
                                result.success = true;
                            }
                        }
                        f.close();
                    }
                    break;
                }

                case OpType::JSON_WRITE: {
                    if (req.data && req.dataLen > 0) {
                        File f = SDManager::openWithRetry(fs, adjustedPath, FILE_WRITE);
                        if (f) {
                            // Data is already JSON string from Lua
                            size_t written = f.write(req.data, req.dataLen);
                            fs_reserve::noteWrite(fs, written);
                            result.success = (written == req.dataLen);
                            f.close();
                        }
                        free(req.data);
                    }
                    break;
                }

                case OpType::RLE_READ: {
                    File f = SDManager::openWithRetry(fs, adjustedPath, FILE_READ);
                    if (f) {
                        size_t fileSize = f.size();
                        if (req.offset < fileSize && req.length > 0) {
                            size_t actualLen = req.length;
                            if (req.offset + actualLen > fileSize) {
                                actualLen = fileSize - req.offset;
                            }
                            uint8_t* compressed = (uint8_t*)malloc(actualLen);
                            if (compressed) {
                                f.seek(req.offset);
                                size_t readLen = f.read(compressed, actualLen);
                                if (readLen == actualLen) {
                                    // Decompress in worker thread
                                    size_t decompLen;
                                    result.data = rleDecompress(compressed, actualLen, &decompLen);
                                    if (result.data) {
                                        result.len = decompLen;
                                        result.success = true;
                                    }
                                }
                                free(compressed);
                            }
                        }
                        f.close();
                    }
                    break;
                }

                case OpType::RLE_READ_RGB565: {
                    File f = SDManager::openWithRetry(fs, adjustedPath, FILE_READ);
                    if (f) {
                        size_t fileSize = f.size();
                        if (req.offset < fileSize && req.length > 0) {
                            size_t actualLen = req.length;
                            if (req.offset + actualLen > fileSize) {
                                actualLen = fileSize - req.offset;
                            }
                            uint8_t* compressed = (uint8_t*)malloc(actualLen);
                            if (compressed) {
                                f.seek(req.offset);
                                size_t readLen = f.read(compressed, actualLen);
                                if (readLen == actualLen) {
                                    // Decompress and convert to RGB565 in one pass
                                    size_t rgb565Len;
                                    result.data = (uint8_t*)rleDecompressToRgb565(
                                        compressed, actualLen, req.palette, &rgb565Len);
                                    if (result.data) {
                                        result.len = rgb565Len;
                                        result.success = true;
                                        LOG("AsyncIO", "RGB565 tile: in=%d out=%d", actualLen, rgb565Len);
                                    } else {
                                        LOG("AsyncIO", "RGB565 conversion failed");
                                    }
                                } else {
                                    LOG("AsyncIO", "RGB565 read mismatch: %d vs %d", readLen, actualLen);
                                }
                                free(compressed);
                            } else {
                                LOG("AsyncIO", "RGB565 malloc failed");
                            }
                        }
                        f.close();
                    } else {
                        LOG("AsyncIO", "RGB565 file open failed: %s", adjustedPath);
                    }
                    break;
                }

                case OpType::AES_ENCRYPT: {
                    if (req.data && req.dataLen > 0 && req.keyLen == 16) {
                        size_t outLen;
                        result.data = aesEncrypt(req.key, req.keyLen, req.data, req.dataLen, &outLen);
                        if (result.data) {
                            result.len = outLen;
                            result.success = true;
                        }
                        free(req.data);
                    }
                    break;
                }

                case OpType::AES_DECRYPT: {
                    if (req.data && req.dataLen > 0 && req.keyLen == 16) {
                        size_t outLen;
                        result.data = aesDecrypt(req.key, req.keyLen, req.data, req.dataLen, &outLen);
                        if (result.data) {
                            result.len = outLen;
                            result.success = true;
                        }
                        free(req.data);
                    }
                    break;
                }

                case OpType::HMAC_SHA256: {
                    if (req.data && req.dataLen > 0 && req.keyLen > 0) {
                        result.data = hmacSha256(req.key, req.keyLen, req.data, req.dataLen);
                        if (result.data) {
                            result.len = 32;  // SHA256 output is always 32 bytes
                            result.success = true;
                        }
                        free(req.data);
                    }
                    break;
                }

                case OpType::HTTP_FETCH: {
                    // The HTTP processor owns the result delivery
                    // (it talks to http_bindings' own response queue).
                    // We don't fill in `result.*` for this op type --
                    // see processResults() below where HTTP_FETCH is a
                    // no-op result so we don't try to resume the
                    // coroutine twice.
                    if (s_http_processor && req.data) {
                        s_http_processor((void*)req.data, req.coroRef);
                    }
                    // Suppress the standard result-queue path. We mark
                    // the coroRef unused so processResults won't touch
                    // the (already resumed-by-http) coroutine.
                    result.coroRef = LUA_NOREF;
                    break;
                }

                case OpType::X25519_SHARED_SECRET: {
                    // Peer's 32-byte Ed25519 pubkey arrives in req.data.
                    // The handler does the Ed25519 → X25519 conversion
                    // and X25519 ECDH internally; we just pass bytes
                    // through. All memory allocation for the result is
                    // ours so we can propagate it to Lua as a string.
                    if (req.data && req.dataLen == 32 && s_x25519_handler) {
                        uint8_t* secret = (uint8_t*)malloc(32);
                        if (secret) {
                            if (s_x25519_handler(req.data, secret)) {
                                result.data = secret;
                                result.len = 32;
                                result.success = true;
                            } else {
                                free(secret);
                            }
                        }
                    }
                    if (req.data) free(req.data);
                    break;
                }
            }

            if (needSdLock) SDManager::unlock();

            if (result.success) self->_statsCompleted++;
            else                self->_statsFailed++;

            xQueueSend(self->_resultQueue, &result, portMAX_DELAY);
        }
    }
}

AsyncIO::Stats AsyncIO::getStats() const {
    Stats s = {};
    s.queued      = _statsQueued;
    s.completed   = _statsCompleted;
    s.failed      = _statsFailed;
    s.in_flight   = _statsQueued - _statsCompleted - _statsFailed;
    s.queue_depth = _requestQueue ? uxQueueMessagesWaiting(_requestQueue) : 0;
    return s;
}

void AsyncIO::update() {
    processResults();
}

// Pushes the Lua value for a finished request onto L. Called through
// lua_protect::call() so an allocation failure is caught.
void AsyncIO::pushResult(lua_State* L, void* ud) {
    const AsyncIO::Result& result = *static_cast<const AsyncIO::Result*>(ud);
    switch (result.type) {
        case AsyncIO::OpType::READ:
        case AsyncIO::OpType::READ_BYTES:
        case AsyncIO::OpType::RLE_READ:
        case AsyncIO::OpType::RLE_READ_RGB565:
        case AsyncIO::OpType::AES_ENCRYPT:
        case AsyncIO::OpType::AES_DECRYPT:
        case AsyncIO::OpType::HMAC_SHA256:
        case AsyncIO::OpType::X25519_SHARED_SECRET:
            if (result.success && result.data) {
                lua_pushlstring(L, (const char*)result.data, result.len);
            } else {
                lua_pushnil(L);
            }
            break;

        case AsyncIO::OpType::WRITE:
        case AsyncIO::OpType::WRITE_BYTES:
        case AsyncIO::OpType::APPEND:
        case AsyncIO::OpType::EXISTS:
        case AsyncIO::OpType::JSON_WRITE:
            lua_pushboolean(L, result.success);
            break;

        case AsyncIO::OpType::JSON_READ:
            // processResults() checked the text parses; hand Lua the raw
            // string (callers decode it with json_decode).
            if (result.success && result.jsonString) {
                lua_pushstring(L, result.jsonString);
            } else {
                lua_pushnil(L);
            }
            break;

        default:
            lua_pushnil(L);
            break;
    }
}

void AsyncIO::processResults() {
    Result result;

    while (xQueueReceive(_resultQueue, &result, 0) == pdTRUE) {
        loop_pacer::noteWork();
        // A crypto result continues a message exchange in Lua (decrypt,
        // verify, acknowledge): run that at the full clock.
        if (result.type == OpType::AES_ENCRYPT || result.type == OpType::AES_DECRYPT
                || result.type == OpType::HMAC_SHA256
                || result.type == OpType::X25519_SHARED_SECRET) {
            loop_pacer::boost();
        }
        if (result.coroRef == LUA_NOREF) {
            if (result.data) free(result.data);
            if (result.jsonString) free(result.jsonString);
            continue;
        }

        // Get coroutine
        lua_rawgeti(_mainState, LUA_REGISTRYINDEX, result.coroRef);
        lua_State* co = lua_tothread(_mainState, -1);
        lua_pop(_mainState, 1);

        if (co) {
            if (result.type == OpType::HTTP_FETCH) {
                // Should never land here -- the worker sets coroRef =
                // LUA_NOREF before sending so this op gets dropped at the
                // top of the loop. Defensive: do nothing if it slips through.
                continue;
            }
            // Build the value on the main state under lua_pcall: a large
            // read result can fail to allocate, and an unprotected
            // allocation error here has no handler and aborts the firmware.
            // On failure the waiting coroutine gets nil, "out of memory".
            if (result.type == OpType::JSON_READ && result.success && result.jsonString) {
                JsonDocument doc;
                if (deserializeJson(doc, result.jsonString)) result.success = false;
            }
            int nargs = 0;
            if (lua_protect::call(_mainState, pushResult, &result, 1) == LUA_OK) {
                if (lua_protect::moveTo(_mainState, co, 1)) {
                    nargs = 1;
                } else {
                    lua_pop(_mainState, 1);
                    nargs = lua_protect::pushOutOfMemory(_mainState, co);
                }
            } else {
                LOG("AsyncIO", "Result (%u bytes) not delivered: %s",
                    (unsigned)result.len, lua_tostring(_mainState, -1));
                lua_pop(_mainState, 1);
                nargs = lua_protect::pushOutOfMemory(_mainState, co);
            }

            // Lua 5.4 lua_resume requires nresults output parameter
            int nresults = 0;
            int status = lua_resume(co, _mainState, nargs, &nresults);
            if (status != LUA_OK && status != LUA_YIELD) {
                const char* errMsg = lua_tostring(co, -1);
                LOG("AsyncIO", "Coroutine error: %s", errMsg);

                // Call global show_error function to display error screen
                lua_getglobal(_mainState, "show_error");
                if (lua_isfunction(_mainState, -1)) {
                    lua_pushstring(_mainState, errMsg ? errMsg : "Unknown coroutine error");
                    lua_pushstring(_mainState, "coroutine");
                    if (lua_pcall(_mainState, 2, 0, 0) != LUA_OK) {
                        LOG("AsyncIO", "Failed to show error: %s", lua_tostring(_mainState, -1));
                        lua_pop(_mainState, 1);
                    }
                } else {
                    lua_pop(_mainState, 1);
                }

                lua_pop(co, 1);
            }
        }

        luaL_unref(_mainState, LUA_REGISTRYINDEX, result.coroRef);
        if (result.data) free(result.data);
        if (result.jsonString) free(result.jsonString);
    }
}

// =============================================================================
// Lua Bindings
// =============================================================================

// Every async_* entry point queues a request and yields; the worker's
// result later resumes the coroutine it stored. From a non-yieldable
// context (a timer or bus callback on the main state) the yield fails
// after the request is queued, and processResults() would then resume
// the main state. Refuse up front with an error that names the cause.
static int asyncNotYieldable(lua_State* L) {
    return luaL_error(L, "async I/O must be called from a coroutine (use spawn)");
}

// async_read(path) - yields coroutine, resumes with data or nil
// Path prefixes: $ (system/embedded), /sd/, /fs/, /img/
int AsyncIO::l_async_read(lua_State* L) {
    const char* path = checkAsyncPath(L, 1);
    if (!path) { lua_pushnil(L); return 1; }

    // Handle $ prefix: embedded system scripts (synchronous, instant)
    if (path[0] == '$') {
        embedded_lua::EmbeddedScript embedded(path);
        if (embedded) {
            lua_pushlstring(L, embedded.data, embedded.size);
        } else {
            lua_pushnil(L);
        }
        return 1;
    }

    // Handle /img/ (embedded) - returns synchronously
    if (strncmp(path, "/img/", 5) == 0) {
        const char* embeddedPath = path + 4;  // Strip "/img"
        embedded_lua::EmbeddedScript embedded(embeddedPath);
        if (embedded) {
            lua_pushlstring(L, embedded.data, embedded.size);
            return 1;
        }
        lua_pushnil(L);
        return 1;
    }

    // Handle /sd/ or /fs/ - async read
    if (strncmp(path, "/sd/", 4) == 0 || strncmp(path, "/fs/", 4) == 0) {
        if (!lua_isyieldable(L)) return asyncNotYieldable(L);
        lua_pushthread(L);
        int coroRef = luaL_ref(L, LUA_REGISTRYINDEX);

        Request req = {};
        req.type = OpType::READ;
        req.coroRef = coroRef;
        strncpy(req.path, path, MAX_PATH - 1);

        if (xQueueSend(AsyncIO::instance()._requestQueue, &req, 0) != pdTRUE) {
            luaL_unref(L, LUA_REGISTRYINDEX, coroRef);
            return luaL_error(L, "async queue full");
        }
        return lua_yield(L, 0);
    }

    // Legacy /scripts/ paths: try SD > FS > embedded
    if (strncmp(path, "/scripts/", 9) == 0) {
        // 1. Check SD card first. Lock around the probe so we don't
        // race with a remount. The SD.exists check is dropped quickly
        // -- if the path is on SD, the actual read happens either via
        // the worker (which takes its own lock for the request) or in
        // the sync fallback below (which re-acquires the lock for the
        // duration of the file ops).
        bool onSd = false;
        if (SDManager::ensureMounted()) {
            SDManager::ScopedLock lk;
            onSd = SD.exists(path);
        }
        if (onSd) {
            if (lua_isyieldable(L)) {
                char sdPath[MAX_PATH];
                snprintf(sdPath, sizeof(sdPath), "/sd%s", path);

                lua_pushthread(L);
                int coroRef = luaL_ref(L, LUA_REGISTRYINDEX);

                Request req = {};
                req.type = OpType::READ;
                req.coroRef = coroRef;
                strncpy(req.path, sdPath, MAX_PATH - 1);

                if (xQueueSend(AsyncIO::instance()._requestQueue, &req, 0) != pdTRUE) {
                    luaL_unref(L, LUA_REGISTRYINDEX, coroRef);
                    return luaL_error(L, "async queue full");
                }
                return lua_yield(L, 0);
            } else {
                // Synchronous fallback for calls outside a coroutine
                SDManager::ScopedLock lk;
                File file = SD.open(path, "r");
                if (file) {
                    size_t fileSize = file.size();
                    char* buffer = (char*)heap_caps_malloc(fileSize + 1, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
                    if (buffer) {
                        size_t bytesRead = file.read((uint8_t*)buffer, fileSize);
                        file.close();
                        lua_pushlstring(L, buffer, bytesRead);
                        heap_caps_free(buffer);
                        return 1;
                    }
                    file.close();
                }
                lua_pushnil(L);
                return 1;
            }
        }

        // 2. Check LittleFS
        if (LittleFS.exists(path)) {
            // Check if we're in a coroutine (can yield) or main thread (must be synchronous)
            if (lua_isyieldable(L)) {
                char fsPath[MAX_PATH];
                snprintf(fsPath, sizeof(fsPath), "/fs%s", path);

                lua_pushthread(L);
                int coroRef = luaL_ref(L, LUA_REGISTRYINDEX);

                Request req = {};
                req.type = OpType::READ;
                req.coroRef = coroRef;
                strncpy(req.path, fsPath, MAX_PATH - 1);

                if (xQueueSend(AsyncIO::instance()._requestQueue, &req, 0) != pdTRUE) {
                    luaL_unref(L, LUA_REGISTRYINDEX, coroRef);
                    return luaL_error(L, "async queue full");
                }
                return lua_yield(L, 0);
            } else {
                // Synchronous fallback for calls outside a coroutine
                File file = LittleFS.open(path, "r");
                if (file) {
                    size_t fileSize = file.size();
                    char* buffer = (char*)heap_caps_malloc(fileSize + 1, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
                    if (buffer) {
                        size_t bytesRead = file.read((uint8_t*)buffer, fileSize);
                        file.close();
                        lua_pushlstring(L, buffer, bytesRead);
                        heap_caps_free(buffer);
                        return 1;
                    }
                    file.close();
                }
                lua_pushnil(L);
                return 1;
            }
        }

        // 3. Fall back to embedded scripts
        embedded_lua::EmbeddedScript embedded(path);
        if (embedded) {
            lua_pushlstring(L, embedded.data, embedded.size);
            return 1;
        }

        lua_pushnil(L);
        return 1;
    }

    // Unknown path format - try async I/O directly
    if (!lua_isyieldable(L)) return asyncNotYieldable(L);
    lua_pushthread(L);
    int coroRef = luaL_ref(L, LUA_REGISTRYINDEX);

    Request req = {};
    req.type = OpType::READ;
    req.coroRef = coroRef;
    strncpy(req.path, path, MAX_PATH - 1);

    if (xQueueSend(AsyncIO::instance()._requestQueue, &req, 0) != pdTRUE) {
        luaL_unref(L, LUA_REGISTRYINDEX, coroRef);
        return luaL_error(L, "async queue full");
    }

    return lua_yield(L, 0);
}

// async_read_bytes(path, offset, len) - yields coroutine, resumes with data or nil
int AsyncIO::l_async_read_bytes(lua_State* L) {
    const char* path = checkAsyncPath(L, 1);
    if (!path) { lua_pushnil(L); return 1; }
    lua_Integer offset = luaL_checkinteger(L, 2);
    lua_Integer len = luaL_checkinteger(L, 3);

    if (offset < 0 || len <= 0) {
        lua_pushnil(L);
        return 1;
    }

    if (!lua_isyieldable(L)) return asyncNotYieldable(L);
    lua_pushthread(L);
    int coroRef = luaL_ref(L, LUA_REGISTRYINDEX);

    Request req = {};
    req.type = OpType::READ_BYTES;
    req.coroRef = coroRef;
    strncpy(req.path, path, MAX_PATH - 1);
    req.offset = (size_t)offset;
    req.length = (size_t)len;

    if (xQueueSend(AsyncIO::instance()._requestQueue, &req, 0) != pdTRUE) {
        luaL_unref(L, LUA_REGISTRYINDEX, coroRef);
        return luaL_error(L, "async queue full");
    }

    return lua_yield(L, 0);
}

// async_write(path, data) - yields coroutine, resumes with true/false
int AsyncIO::l_async_write(lua_State* L) {
    const char* path = checkAsyncPath(L, 1);
    if (!path) { lua_pushboolean(L, 0); return 1; }
    size_t dataLen;
    const char* data = luaL_checklstring(L, 2, &dataLen);

    if (!lua_isyieldable(L)) return asyncNotYieldable(L);
    lua_pushthread(L);
    int coroRef = luaL_ref(L, LUA_REGISTRYINDEX);

    uint8_t* dataCopy = (uint8_t*)malloc(dataLen);
    if (!dataCopy) {
        luaL_unref(L, LUA_REGISTRYINDEX, coroRef);
        return luaL_error(L, "out of memory");
    }
    memcpy(dataCopy, data, dataLen);

    Request req = {};
    req.type = OpType::WRITE;
    req.coroRef = coroRef;
    strncpy(req.path, path, MAX_PATH - 1);
    req.data = dataCopy;
    req.dataLen = dataLen;

    if (xQueueSend(AsyncIO::instance()._requestQueue, &req, 0) != pdTRUE) {
        free(dataCopy);
        luaL_unref(L, LUA_REGISTRYINDEX, coroRef);
        return luaL_error(L, "async queue full");
    }

    return lua_yield(L, 0);
}

// async_write_bytes(path, offset, data) - yields coroutine, resumes with true/false
int AsyncIO::l_async_write_bytes(lua_State* L) {
    const char* path = checkAsyncPath(L, 1);
    if (!path) { lua_pushboolean(L, 0); return 1; }
    lua_Integer offset = luaL_checkinteger(L, 2);
    size_t dataLen;
    const char* data = luaL_checklstring(L, 3, &dataLen);

    if (offset < 0) {
        lua_pushboolean(L, false);
        return 1;
    }

    if (!lua_isyieldable(L)) return asyncNotYieldable(L);
    lua_pushthread(L);
    int coroRef = luaL_ref(L, LUA_REGISTRYINDEX);

    uint8_t* dataCopy = (uint8_t*)malloc(dataLen);
    if (!dataCopy) {
        luaL_unref(L, LUA_REGISTRYINDEX, coroRef);
        return luaL_error(L, "out of memory");
    }
    memcpy(dataCopy, data, dataLen);

    Request req = {};
    req.type = OpType::WRITE_BYTES;
    req.coroRef = coroRef;
    strncpy(req.path, path, MAX_PATH - 1);
    req.data = dataCopy;
    req.dataLen = dataLen;
    req.offset = (size_t)offset;

    if (xQueueSend(AsyncIO::instance()._requestQueue, &req, 0) != pdTRUE) {
        free(dataCopy);
        luaL_unref(L, LUA_REGISTRYINDEX, coroRef);
        return luaL_error(L, "async queue full");
    }

    return lua_yield(L, 0);
}

// async_append(path, data) - yields coroutine, resumes with true/false
int AsyncIO::l_async_append(lua_State* L) {
    const char* path = checkAsyncPath(L, 1);
    if (!path) { lua_pushboolean(L, 0); return 1; }
    size_t dataLen;
    const char* data = luaL_checklstring(L, 2, &dataLen);

    if (!lua_isyieldable(L)) return asyncNotYieldable(L);
    lua_pushthread(L);
    int coroRef = luaL_ref(L, LUA_REGISTRYINDEX);

    uint8_t* dataCopy = (uint8_t*)malloc(dataLen);
    if (!dataCopy) {
        luaL_unref(L, LUA_REGISTRYINDEX, coroRef);
        return luaL_error(L, "out of memory");
    }
    memcpy(dataCopy, data, dataLen);

    Request req = {};
    req.type = OpType::APPEND;
    req.coroRef = coroRef;
    strncpy(req.path, path, MAX_PATH - 1);
    req.data = dataCopy;
    req.dataLen = dataLen;

    if (xQueueSend(AsyncIO::instance()._requestQueue, &req, 0) != pdTRUE) {
        free(dataCopy);
        luaL_unref(L, LUA_REGISTRYINDEX, coroRef);
        return luaL_error(L, "async queue full");
    }

    return lua_yield(L, 0);
}

// async_exists(path) - yields coroutine, resumes with true/false
int AsyncIO::l_async_exists(lua_State* L) {
    const char* path = checkAsyncPath(L, 1);
    if (!path) { lua_pushboolean(L, 0); return 1; }

    if (!lua_isyieldable(L)) return asyncNotYieldable(L);
    lua_pushthread(L);
    int coroRef = luaL_ref(L, LUA_REGISTRYINDEX);

    Request req = {};
    req.type = OpType::EXISTS;
    req.coroRef = coroRef;
    strncpy(req.path, path, MAX_PATH - 1);

    if (xQueueSend(AsyncIO::instance()._requestQueue, &req, 0) != pdTRUE) {
        luaL_unref(L, LUA_REGISTRYINDEX, coroRef);
        return luaL_error(L, "async queue full");
    }

    return lua_yield(L, 0);
}

// async_json_read(path) - yields coroutine, resumes with JSON string or nil
int AsyncIO::l_async_json_read(lua_State* L) {
    const char* path = checkAsyncPath(L, 1);
    if (!path) { lua_pushnil(L); return 1; }

    if (!lua_isyieldable(L)) return asyncNotYieldable(L);
    lua_pushthread(L);
    int coroRef = luaL_ref(L, LUA_REGISTRYINDEX);

    Request req = {};
    req.type = OpType::JSON_READ;
    req.coroRef = coroRef;
    strncpy(req.path, path, MAX_PATH - 1);

    if (xQueueSend(AsyncIO::instance()._requestQueue, &req, 0) != pdTRUE) {
        luaL_unref(L, LUA_REGISTRYINDEX, coroRef);
        return luaL_error(L, "async queue full");
    }

    return lua_yield(L, 0);
}

// async_json_write(path, json_string) - yields coroutine, resumes with true/false
int AsyncIO::l_async_json_write(lua_State* L) {
    const char* path = checkAsyncPath(L, 1);
    if (!path) { lua_pushboolean(L, 0); return 1; }
    size_t jsonLen;
    const char* jsonStr = luaL_checklstring(L, 2, &jsonLen);

    if (!lua_isyieldable(L)) return asyncNotYieldable(L);
    lua_pushthread(L);
    int coroRef = luaL_ref(L, LUA_REGISTRYINDEX);

    uint8_t* dataCopy = (uint8_t*)malloc(jsonLen);
    if (!dataCopy) {
        luaL_unref(L, LUA_REGISTRYINDEX, coroRef);
        return luaL_error(L, "out of memory");
    }
    memcpy(dataCopy, jsonStr, jsonLen);

    Request req = {};
    req.type = OpType::JSON_WRITE;
    req.coroRef = coroRef;
    strncpy(req.path, path, MAX_PATH - 1);
    req.data = dataCopy;
    req.dataLen = jsonLen;

    if (xQueueSend(AsyncIO::instance()._requestQueue, &req, 0) != pdTRUE) {
        free(dataCopy);
        luaL_unref(L, LUA_REGISTRYINDEX, coroRef);
        return luaL_error(L, "async queue full");
    }

    return lua_yield(L, 0);
}

// async_rle_read(path, offset, len) - yields coroutine, resumes with decompressed data or nil
int AsyncIO::l_async_rle_read(lua_State* L) {
    const char* path = checkAsyncPath(L, 1);
    if (!path) { lua_pushnil(L); return 1; }
    lua_Integer offset = luaL_checkinteger(L, 2);
    lua_Integer len = luaL_checkinteger(L, 3);

    if (offset < 0 || len <= 0) {
        lua_pushnil(L);
        return 1;
    }

    if (!lua_isyieldable(L)) return asyncNotYieldable(L);
    lua_pushthread(L);
    int coroRef = luaL_ref(L, LUA_REGISTRYINDEX);

    Request req = {};
    req.type = OpType::RLE_READ;
    req.coroRef = coroRef;
    strncpy(req.path, path, MAX_PATH - 1);
    req.offset = (size_t)offset;
    req.length = (size_t)len;

    if (xQueueSend(AsyncIO::instance()._requestQueue, &req, 0) != pdTRUE) {
        luaL_unref(L, LUA_REGISTRYINDEX, coroRef);
        return luaL_error(L, "async queue full");
    }

    return lua_yield(L, 0);
}

// async_rle_read_rgb565(path, offset, len, palette) - yields, resumes with RGB565 data
// Combines RLE decompression and 3-bit to RGB565 conversion in one async operation
// Returns 128KB of RGB565 data ready for draw_bitmap
int AsyncIO::l_async_rle_read_rgb565(lua_State* L) {
    const char* path = checkAsyncPath(L, 1);
    if (!path) { lua_pushnil(L); return 1; }
    lua_Integer offset = luaL_checkinteger(L, 2);
    lua_Integer len = luaL_checkinteger(L, 3);
    luaL_checktype(L, 4, LUA_TTABLE);

    if (offset < 0 || len <= 0) {
        lua_pushnil(L);
        return 1;
    }

    if (!lua_isyieldable(L)) return asyncNotYieldable(L);
    lua_pushthread(L);
    int coroRef = luaL_ref(L, LUA_REGISTRYINDEX);

    Request req = {};
    req.type = OpType::RLE_READ_RGB565;
    req.coroRef = coroRef;
    strncpy(req.path, path, MAX_PATH - 1);
    req.offset = (size_t)offset;
    req.length = (size_t)len;

    // Copy palette from Lua table (8 RGB565 values, 1-indexed in Lua)
    for (int i = 0; i < 8; i++) {
        lua_rawgeti(L, 4, i + 1);
        req.palette[i] = (uint16_t)lua_tointeger(L, -1);
        lua_pop(L, 1);
    }

    if (xQueueSend(AsyncIO::instance()._requestQueue, &req, 0) != pdTRUE) {
        luaL_unref(L, LUA_REGISTRYINDEX, coroRef);
        return luaL_error(L, "async queue full");
    }

    return lua_yield(L, 0);
}

// async_aes_encrypt(key, plaintext) - yields coroutine, resumes with ciphertext or nil
int AsyncIO::l_async_aes_encrypt(lua_State* L) {
    size_t keyLen, dataLen;
    const char* key = luaL_checklstring(L, 1, &keyLen);
    const char* data = luaL_checklstring(L, 2, &dataLen);

    if (keyLen != 16) {
        lua_pushnil(L);
        lua_pushstring(L, "Key must be 16 bytes");
        return 2;
    }

    if (!lua_isyieldable(L)) return asyncNotYieldable(L);
    lua_pushthread(L);
    int coroRef = luaL_ref(L, LUA_REGISTRYINDEX);

    uint8_t* dataCopy = (uint8_t*)malloc(dataLen);
    if (!dataCopy) {
        luaL_unref(L, LUA_REGISTRYINDEX, coroRef);
        return luaL_error(L, "out of memory");
    }
    memcpy(dataCopy, data, dataLen);

    Request req = {};
    req.type = OpType::AES_ENCRYPT;
    req.coroRef = coroRef;
    req.data = dataCopy;
    req.dataLen = dataLen;
    memcpy(req.key, key, keyLen);
    req.keyLen = keyLen;

    if (xQueueSend(AsyncIO::instance()._requestQueue, &req, 0) != pdTRUE) {
        free(dataCopy);
        luaL_unref(L, LUA_REGISTRYINDEX, coroRef);
        return luaL_error(L, "async queue full");
    }

    return lua_yield(L, 0);
}

// async_aes_decrypt(key, ciphertext) - yields coroutine, resumes with plaintext or nil
int AsyncIO::l_async_aes_decrypt(lua_State* L) {
    size_t keyLen, dataLen;
    const char* key = luaL_checklstring(L, 1, &keyLen);
    const char* data = luaL_checklstring(L, 2, &dataLen);

    if (keyLen != 16) {
        lua_pushnil(L);
        lua_pushstring(L, "Key must be 16 bytes");
        return 2;
    }

    if (dataLen == 0 || dataLen % 16 != 0) {
        lua_pushnil(L);
        lua_pushstring(L, "Ciphertext must be multiple of 16 bytes");
        return 2;
    }

    if (!lua_isyieldable(L)) return asyncNotYieldable(L);
    lua_pushthread(L);
    int coroRef = luaL_ref(L, LUA_REGISTRYINDEX);

    uint8_t* dataCopy = (uint8_t*)malloc(dataLen);
    if (!dataCopy) {
        luaL_unref(L, LUA_REGISTRYINDEX, coroRef);
        return luaL_error(L, "out of memory");
    }
    memcpy(dataCopy, data, dataLen);

    Request req = {};
    req.type = OpType::AES_DECRYPT;
    req.coroRef = coroRef;
    req.data = dataCopy;
    req.dataLen = dataLen;
    memcpy(req.key, key, keyLen);
    req.keyLen = keyLen;

    if (xQueueSend(AsyncIO::instance()._requestQueue, &req, 0) != pdTRUE) {
        free(dataCopy);
        luaL_unref(L, LUA_REGISTRYINDEX, coroRef);
        return luaL_error(L, "async queue full");
    }

    return lua_yield(L, 0);
}

// async_x25519_shared_secret(peer_pub_key) — yields coroutine, resumes
// with the 32-byte ECDH shared secret or nil. Peer key must be the raw
// 32-byte Ed25519 public key (the conversion to X25519 happens inside
// the installed handler). Offloaded to the worker thread because the
// curve op costs ~20-50 ms on ESP32-S3 (no HW accel for X25519).
int AsyncIO::l_async_x25519_shared_secret(lua_State* L) {
    size_t keyLen;
    const char* peer = luaL_checklstring(L, 1, &keyLen);

    if (keyLen != 32) {
        lua_pushnil(L);
        lua_pushstring(L, "Peer public key must be 32 bytes");
        return 2;
    }

    if (!lua_isyieldable(L)) return asyncNotYieldable(L);
    lua_pushthread(L);
    int coroRef = luaL_ref(L, LUA_REGISTRYINDEX);

    uint8_t* dataCopy = (uint8_t*)malloc(keyLen);
    if (!dataCopy) {
        luaL_unref(L, LUA_REGISTRYINDEX, coroRef);
        return luaL_error(L, "out of memory");
    }
    memcpy(dataCopy, peer, keyLen);

    Request req = {};
    req.type = OpType::X25519_SHARED_SECRET;
    req.coroRef = coroRef;
    req.data = dataCopy;
    req.dataLen = keyLen;

    if (xQueueSend(AsyncIO::instance()._requestQueue, &req, 0) != pdTRUE) {
        free(dataCopy);
        luaL_unref(L, LUA_REGISTRYINDEX, coroRef);
        return luaL_error(L, "async queue full");
    }

    return lua_yield(L, 0);
}

// async_hmac_sha256(key, data) - yields coroutine, resumes with 32-byte MAC or nil
int AsyncIO::l_async_hmac_sha256(lua_State* L) {
    size_t keyLen, dataLen;
    const char* key = luaL_checklstring(L, 1, &keyLen);
    const char* data = luaL_checklstring(L, 2, &dataLen);

    if (keyLen > MAX_KEY) {
        lua_pushnil(L);
        lua_pushstring(L, "Key too long");
        return 2;
    }

    if (!lua_isyieldable(L)) return asyncNotYieldable(L);
    lua_pushthread(L);
    int coroRef = luaL_ref(L, LUA_REGISTRYINDEX);

    uint8_t* dataCopy = (uint8_t*)malloc(dataLen);
    if (!dataCopy) {
        luaL_unref(L, LUA_REGISTRYINDEX, coroRef);
        return luaL_error(L, "out of memory");
    }
    memcpy(dataCopy, data, dataLen);

    Request req = {};
    req.type = OpType::HMAC_SHA256;
    req.coroRef = coroRef;
    req.data = dataCopy;
    req.dataLen = dataLen;
    memcpy(req.key, key, keyLen);
    req.keyLen = keyLen;

    if (xQueueSend(AsyncIO::instance()._requestQueue, &req, 0) != pdTRUE) {
        free(dataCopy);
        luaL_unref(L, LUA_REGISTRYINDEX, coroRef);
        return luaL_error(L, "async queue full");
    }

    return lua_yield(L, 0);
}

void AsyncIO::registerBindings(lua_State* L) {
    // File I/O
    lua_register(L, "async_read", l_async_read);
    // async_read_bytes lives under ez.storage.async_read_bytes — see the
    // storage bindings table; registered there alongside read_bytes so
    // callers find both on the same namespace.
    lua_register(L, "async_write", l_async_write);
    lua_register(L, "async_write_bytes", l_async_write_bytes);
    lua_register(L, "async_append", l_async_append);
    lua_register(L, "async_exists", l_async_exists);

    // JSON
    lua_register(L, "async_json_read", l_async_json_read);
    lua_register(L, "async_json_write", l_async_json_write);

    // Data processing
    lua_register(L, "async_rle_read", l_async_rle_read);
    lua_register(L, "async_rle_read_rgb565", l_async_rle_read_rgb565);

    // Crypto
    lua_register(L, "async_aes_encrypt", l_async_aes_encrypt);
    lua_register(L, "async_aes_decrypt", l_async_aes_decrypt);
    lua_register(L, "async_hmac_sha256", l_async_hmac_sha256);
    lua_register(L, "async_x25519_shared_secret", l_async_x25519_shared_secret);

    LOG("AsyncIO", "Registered Lua bindings");
}
