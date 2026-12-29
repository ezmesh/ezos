#include "fs_reserve.h"
#include "log.h"

#include <freertos/FreeRTOS.h>
#include <freertos/semphr.h>
#include <string.h>
#include <stdio.h>
#include <LittleFS.h>
#include <esp_heap_caps.h>

namespace {

SemaphoreHandle_t g_serialMutex = nullptr;
portMUX_TYPE g_serialMuxInit = portMUX_INITIALIZER_UNLOCKED;

}  // namespace

void serial_lock() {
    // Lazily create the mutex; the spinlock makes first use from two
    // tasks at once safe. Before the scheduler starts there is nothing
    // to serialise against, so skip locking entirely.
    if (xTaskGetSchedulerState() == taskSCHEDULER_NOT_STARTED) return;
    if (!g_serialMutex) {
        SemaphoreHandle_t m = xSemaphoreCreateRecursiveMutex();
        portENTER_CRITICAL(&g_serialMuxInit);
        if (!g_serialMutex) { g_serialMutex = m; m = nullptr; }
        portEXIT_CRITICAL(&g_serialMuxInit);
        if (m) vSemaphoreDelete(m);
    }
    if (g_serialMutex) xSemaphoreTakeRecursive(g_serialMutex, portMAX_DELAY);
}

void serial_unlock() {
    if (xTaskGetSchedulerState() == taskSCHEDULER_NOT_STARTED) return;
    if (g_serialMutex) xSemaphoreGiveRecursive(g_serialMutex);
}

namespace {

// 16 KiB of recent log lines. ~250 lines at the typical 60 chars/line
// budget, which is plenty to capture a boot run plus a screen or two
// of post-boot activity. Sized so a single GET /logs response fits in
// one chunked Lua string buffer on the host side without paging.
constexpr size_t LOG_BUF_SIZE = 16 * 1024;

// Allocated on first use, in PSRAM when available: as a static array it
// took 16 KiB of internal DRAM (.bss), which is the scarcest memory on
// the board once WiFi is up. Only touched under g_mutex from tasks (never
// from an ISR), so PSRAM is safe. g_mutex stays null until the buffer
// exists, and every reader/writer already checks g_mutex.
char*    g_buf   = nullptr;
size_t   g_head  = 0;   // next write position
size_t   g_count = 0;   // bytes currently stored, capped at LOG_BUF_SIZE
// Cumulative byte counters for the streaming drain API. uint64_t
// would still take ~9 trillion years to wrap at any plausible log
// rate, so no overflow handling needed.
uint64_t g_total   = 0;  // every byte ever appended
uint64_t g_drained = 0;  // bytes already returned by drain()
SemaphoreHandle_t g_mutex = nullptr;

void ensure_init() {
    if (!g_buf) {
        g_buf = static_cast<char*>(heap_caps_malloc(
            LOG_BUF_SIZE, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT));
        if (!g_buf) g_buf = static_cast<char*>(malloc(LOG_BUF_SIZE));
        if (!g_buf) return;
    }
    if (!g_mutex) {
        g_mutex = xSemaphoreCreateMutex();
    }
}

// Append raw bytes to the ring buffer. Caller already holds the mutex.
void append_raw(const char* data, size_t n) {
    if (n >= LOG_BUF_SIZE) {
        // Single line is bigger than our entire buffer -- keep only the
        // tail so we don't end up looping the same line over itself.
        data += (n - LOG_BUF_SIZE);
        n = LOG_BUF_SIZE;
    }

    size_t first = LOG_BUF_SIZE - g_head;
    if (n <= first) {
        memcpy(g_buf + g_head, data, n);
        g_head = (g_head + n) % LOG_BUF_SIZE;
    } else {
        memcpy(g_buf + g_head, data, first);
        memcpy(g_buf, data + first, n - first);
        g_head = n - first;
    }
    g_count = (g_count + n > LOG_BUF_SIZE) ? LOG_BUF_SIZE : g_count + n;
    g_total += n;
}

} // namespace

void log_buffer_appendf(const char* prefix, const char* fmt, ...) {
    ensure_init();

    char line[256];
    int  hlen = prefix ? snprintf(line, sizeof(line), "%s", prefix) : 0;
    if (hlen < 0) hlen = 0;
    if ((size_t)hlen >= sizeof(line) - 1) hlen = sizeof(line) - 1;

    va_list args;
    va_start(args, fmt);
    int blen = vsnprintf(line + hlen, sizeof(line) - hlen - 1, fmt, args);
    va_end(args);
    if (blen < 0) blen = 0;

    size_t total = hlen + blen;
    if (total >= sizeof(line) - 1) total = sizeof(line) - 1;
    line[total] = '\n';
    total += 1;

    if (g_mutex && xSemaphoreTake(g_mutex, pdMS_TO_TICKS(20)) == pdTRUE) {
        append_raw(line, total);
        xSemaphoreGive(g_mutex);
    } else {
        // Best-effort write without the lock. Two concurrent appends
        // can interleave bytes, but losing log fidelity under
        // contention is preferable to dropping the line entirely.
        append_raw(line, total);
    }
}

size_t log_buffer_drain(char* out, size_t cap) {
    ensure_init();
    if (cap == 0) return 0;

    size_t n = 0;
    if (g_mutex && xSemaphoreTake(g_mutex, pdMS_TO_TICKS(50)) == pdTRUE) {
        // Bytes the producer has written that we haven't yet emitted.
        uint64_t pending = g_total - g_drained;
        if (pending == 0) {
            xSemaphoreGive(g_mutex);
            return 0;
        }
        // Bytes still actually present in the ring. If the producer
        // wrote faster than we've been draining and bytes have
        // already rolled out the back, fast-forward the cursor to
        // the oldest still-present byte -- we accept losing the gap
        // rather than re-emitting older data.
        uint64_t available = (uint64_t)g_count;
        if (pending > available) {
            g_drained = g_total - available;
            pending   = available;
        }

        n = (pending < (uint64_t)cap) ? (size_t)pending : cap;
        // Ring layout: g_count valid bytes ending at g_head. The
        // first byte of valid data sits at (g_head - g_count) mod
        // LOG_BUF_SIZE; we want to start `skip` bytes into that
        // window where skip = drained-bytes already past the oldest
        // available byte.
        size_t skip = (size_t)(g_drained - (g_total - g_count));
        size_t tail_start =
            (g_head + LOG_BUF_SIZE - g_count + skip) % LOG_BUF_SIZE;
        size_t first = LOG_BUF_SIZE - tail_start;
        if (n <= first) {
            memcpy(out, g_buf + tail_start, n);
        } else {
            memcpy(out, g_buf + tail_start, first);
            memcpy(out + first, g_buf, n - first);
        }
        g_drained += n;
        xSemaphoreGive(g_mutex);
    }
    return n;
}

size_t log_buffer_snapshot(char* out, size_t cap) {
    ensure_init();
    if (cap == 0) return 0;

    size_t n = 0;
    if (g_mutex && xSemaphoreTake(g_mutex, pdMS_TO_TICKS(50)) == pdTRUE) {
        n = g_count < cap ? g_count : cap;
        // Skip past anything we'll truncate. The "older entries" we
        // drop here come from the start of the ring -- we still want
        // the newest `cap` bytes when the buffer is bigger than `cap`.
        size_t skip = (g_count > n) ? (g_count - n) : 0;
        size_t tail_start = (g_head + LOG_BUF_SIZE - g_count + skip) % LOG_BUF_SIZE;

        size_t first = LOG_BUF_SIZE - tail_start;
        if (n <= first) {
            memcpy(out, g_buf + tail_start, n);
        } else {
            memcpy(out, g_buf + tail_start, first);
            memcpy(out + first, g_buf, n - first);
        }
        xSemaphoreGive(g_mutex);
    }
    return n;
}

void log_panic_flush(const char* reason) {
    // The Lua flusher won't run again before the device tips over,
    // so pull the whole ring from RAM to flash here. Best-effort:
    // any failure (LittleFS not mounted yet, mutex held by the
    // panicking task, disk full) just no-ops -- there's nothing
    // sensible to do besides eating the loss.
    ensure_init();
    if (!reason) reason = "?";

    // Allocate the scratch from PSRAM on demand. A static [16 KiB]
    // buffer was the obvious thing -- panic-time, no heap roulette
    // -- but it permanently steals DMA-capable internal SRAM that
    // WiFi's RX buffers need at radio init. Free internal RAM at
    // runtime is tight (~15 KiB on this build) so 16 KiB of
    // unconditionally-resident BSS is what blocks esp_wifi_init
    // (Expected to init 4 rx buffer, actual is 0 / ESP_ERR_NO_MEM).
    //
    // PSRAM is independent of the regular heap and stays reachable
    // during a graceful shutdown (FreeRTOS still alive). For genuine
    // hard panics the shutdown handler doesn't run anyway -- those
    // are caught by the coredump partition, not this path.
    char* buf = (char*)heap_caps_malloc(LOG_BUF_SIZE, MALLOC_CAP_SPIRAM);
    if (!buf) buf = (char*)malloc(LOG_BUF_SIZE);
    size_t n = 0;

    // Use a short timeout; if the producer task is wedged we give
    // up rather than hanging the shutdown. The mutex is only held
    // for low-microsecond memcpys in normal operation, so any
    // failure to acquire here is a strong signal we're in deep
    // trouble.
    if (buf && g_mutex && xSemaphoreTake(g_mutex, pdMS_TO_TICKS(100)) == pdTRUE) {
        n = g_count;
        size_t tail_start = (g_head + LOG_BUF_SIZE - g_count) % LOG_BUF_SIZE;
        size_t first = LOG_BUF_SIZE - tail_start;
        if (n <= first) {
            memcpy(buf, g_buf + tail_start, n);
        } else {
            memcpy(buf, g_buf + tail_start, first);
            memcpy(buf + first, g_buf, n - first);
        }
        xSemaphoreGive(g_mutex);
    }

    // Mount-check via the public API. LittleFS.begin() is idempotent
    // -- if main.cpp already ran it, this returns immediately; if
    // somehow it didn't (rare path: crash during init), we still
    // get a working FS.
    if (!LittleFS.begin(false)) {
        if (buf) free(buf);
        return;
    }

    // A full /fs makes LittleFS assert on the next metadata write; skip
    // the flush rather than panic again inside the panic handler.
    if (!fs_reserve::littleFsHasRoom()) {
        if (buf) free(buf);
        return;
    }

    // Make sure /logs exists. mkdir on an existing dir is a no-op.
    LittleFS.mkdir("/logs");

    File f = LittleFS.open("/logs/system.log", "a");
    if (!f) {
        if (buf) free(buf);
        return;
    }

    char marker[96];
    int mlen = snprintf(marker, sizeof(marker),
        "==== panic flush %s ms=%lu ====\n",
        reason, (unsigned long)millis());
    if (mlen > 0) {
        f.write((const uint8_t*)marker, (size_t)mlen);
    }
    // Charge the whole flush to the write budget up front.
    fs_reserve::noteWrite(&LittleFS, (mlen > 0 ? size_t(mlen) : 0) + (buf ? n : 0) + 1);
    // Skip the body if PSRAM alloc failed -- the marker still lands
    // on disk so the user can see "something happened" even if the
    // ring contents themselves were lost.
    if (buf && n > 0) {
        f.write((const uint8_t*)buf, n);
        // Make sure the last line is newline-terminated so the
        // shell `logs` command and the screen viewer don't glue
        // unrelated lines together when reading back.
        if (buf[n - 1] != '\n') {
            f.write((const uint8_t*)"\n", 1);
        }
    }
    f.close();
    if (buf) free(buf);
}
