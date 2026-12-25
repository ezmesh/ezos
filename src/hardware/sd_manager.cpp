#include "sd_manager.h"
#include "../config.h"

#include <Arduino.h>
#include <SD.h>
#include <SPI.h>
#include <esp_heap_caps.h>

#include "../util/log.h"
#include "../util/fs_reserve.h"

namespace SDManager {

// Recursive mutex: callers may legitimately hold the lock across a
// helper that also locks (e.g. openWithRetry -> remount on retry). Built
// once on first use; FreeRTOS doesn't expose a constexpr SemaphoreHandle
// initialiser, so lazy construction in ensureLockExists() is the
// idiomatic pattern.
static SemaphoreHandle_t g_mutex = nullptr;
static bool g_mounted = false;
static bool g_spiBegun = false;

static void ensureLockExists() {
    // The first caller wins. After this returns the mutex pointer is
    // stable, so the rest of the API can read g_mutex without a fence.
    // Concurrent first-callers would race here, but the only way to
    // reach SDManager before any other code is from setup(), which
    // runs single-threaded -- by the time the AsyncIO worker on Core 0
    // pulls its first request the lock has long been created.
    if (!g_mutex) {
        g_mutex = xSemaphoreCreateRecursiveMutex();
    }
}

void lock() {
    ensureLockExists();
    xSemaphoreTakeRecursive(g_mutex, portMAX_DELAY);
}

void unlock() {
    xSemaphoreGiveRecursive(g_mutex);
}

ScopedLock::ScopedLock()  { lock(); }
ScopedLock::~ScopedLock() { unlock(); }

bool isMounted() {
    // No lock taken: this is a hint, not a guarantee. Callers that need
    // certainty should ensureMounted() (which locks) before opening.
    return g_mounted;
}

bool ensureMounted() {
    ScopedLock lk;
    if (g_mounted) return true;

    if (!g_spiBegun) {
        SPI.begin(SD_SCLK, SD_MISO, SD_MOSI, SD_CS);
        g_spiBegun = true;
    }

    if (SD.begin(SD_CS)) {
        g_mounted = true;
        LOG("SD", "SD card mounted");
        return true;
    }

    LOG("SD", "SD card not available");
    return false;
}

FormatResult formatUnreadable(bool force) {
    ScopedLock lk;
    if (!g_spiBegun) {
        SPI.begin(SD_SCLK, SD_MISO, SD_MOSI, SD_CS);
        g_spiBegun = true;
    }
    if (g_mounted) {
        SD.end();
        g_mounted = false;
    }
    // A plain mount first: success means there is a readable filesystem
    // and the card must be left alone.
    if (SD.begin(SD_CS)) {
        if (!force) {
            g_mounted = true;
            return FormatResult::AlreadyReadable;
        }
        // Blank sector 0 so the next mount sees no filesystem.
        static uint8_t zeros[512] = {0};
        bool wiped = SD.writeRAW(zeros, 0);
        SD.end();
        if (!wiped) return FormatResult::NoCard;
    }
    // format_if_empty only runs f_mkfs when f_mount reports
    // FR_NO_FILESYSTEM; a missing or unresponsive card still fails here.
    if (SD.begin(SD_CS, SPI, 4000000, "/sd", 5, /*format_if_empty=*/true)) {
        g_mounted = true;
        LOG("SD", "SD card formatted and mounted");
        return FormatResult::Formatted;
    }
    LOG("SD", "SD format failed");
    return FormatResult::NoCard;
}

bool remount() {
    ScopedLock lk;
    if (g_mounted) {
        SD.end();
        g_mounted = false;
    }
    if (SD.begin(SD_CS)) {
        g_mounted = true;
        LOG("SD", "SD card remounted");
        return true;
    }
    LOG("SD", "SD card remount failed");
    return false;
}

bool internalHeapOkForOpen() {
    return heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT)
        >= kMinInternalForOpen;
}

static uint32_t g_openRefused = 0;

File openWithRetry(fs::FS* fs, const char* path, const char* mode) {
    // newlib's fopen() creates a per-FILE recursive mutex from internal
    // RAM and calls abort() if that allocation fails (locks.c
    // lock_init_generic), so an open with internal RAM exhausted reboots
    // the device instead of returning NULL (issue #559). Refuse the open
    // up front; callers already handle a false File as an I/O error.
    if (!internalHeapOkForOpen()) {
        if ((g_openRefused++ & 0x3F) == 0) {
            LOG("SD", "open refused, internal heap low: largest=%u free=%u path=%s",
                (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT),
                (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL),
                path ? path : "?");
        }
        return File();
    }
    if (fs == &LittleFS && fs_reserve::isWriteMode(mode) &&
        !fs_reserve::littleFsHasRoom()) {
        // Rate-limited: log_persist appends the log buffer to /fs, so an
        // unthrottled line here would feed itself on every flush.
        static uint32_t lastFullLog = 0;
        static bool loggedFull = false;
        uint32_t now = millis();
        if (!loggedFull || now - lastFullLog > 60000) {
            loggedFull = true;
            lastFullLog = now;
            LOG("FS", "open refused, /fs full: path=%s", path ? path : "?");
        }
        return File();
    }
    if (fs != &SD) return fs->open(path, mode);
    // Hold the SD mutex across the open, the probe and any remount so the
    // AsyncIO worker cannot touch the card in between.
    ScopedLock lk;
    File f = fs->open(path, mode);
    if (f) return f;
    // Most failed opens are ordinary (a missing file, a missing parent
    // directory). Only remount when the card itself no longer answers:
    // remounting tears down FATFS under every other open handle, such as
    // a voice note being recorded.
    File root = SD.open("/");
    if (root) {
        root.close();
        return f;
    }
    if (remount()) {
        f = fs->open(path, mode);
    }
    return f;
}

}  // namespace SDManager
