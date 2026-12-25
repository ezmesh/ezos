// ez.debug.* -- introspection bindings used by the on-device test
// suite (tools/remote/tests/). The pytest harness calls these via
// ez_remote.py -e to: drain the AsyncIO queue between cases, force
// an SD remount to exercise the openWithRetry path, snapshot heap
// pressure around suspect operations, and pull the most recent
// reset_reason + coredump_status in one call so a test can assert
// "no panic happened during this case".
//
// Kept separate from system_bindings on purpose: this is test-only
// scaffolding, and grouping it under ez.debug makes the boundary
// obvious to anyone reading app Lua.

// @module ez.debug
// @brief Test-only introspection helpers for the on-device pytest suite.
// @description
//   Exposes AsyncIO queue stats (asyncio_stats), SD remount (sd_remount),
//   heap snapshots (heap), and last-panic details (last_panic). Intended
//   for use by tools/remote/tests only -- not part of the public Lua API.
// @end

#include "debug_bindings.h"
#include "../lua_bindings.h"
#include "../async.h"
#include "../lua_runtime.h"
#include "../../hardware/sd_manager.h"

#include <Arduino.h>
#include <esp_heap_caps.h>
#include <esp_core_dump.h>
#include <esp_system.h>
#include <esp_timer.h>
#include <driver/gpio.h>
#include <soc/gpio_reg.h>

extern "C" {
#include <lualib.h>
#include <lauxlib.h>
}

// @lua ez.debug.asyncio_stats() -> { queued, completed, failed, in_flight, queue_depth }
// @brief Snapshot of the AsyncIO worker counters
// @description Returns a table with the running totals of requests
// that have entered the Core 0 worker, completed successfully, failed,
// the live in-flight count (queued - completed - failed), and the
// current `uxQueueMessagesWaiting` depth. Test fixtures use this to
// poll until `in_flight == 0` before asserting on side effects.
// @example
// local s = ez.debug.asyncio_stats()
// print(s.in_flight, s.queue_depth)
// @end
LUA_FUNCTION(l_debug_asyncio_stats) {
    AsyncIO::Stats s = AsyncIO::instance().getStats();
    lua_newtable(L);
    lua_pushinteger(L, (lua_Integer)s.queued);      lua_setfield(L, -2, "queued");
    lua_pushinteger(L, (lua_Integer)s.completed);   lua_setfield(L, -2, "completed");
    lua_pushinteger(L, (lua_Integer)s.failed);      lua_setfield(L, -2, "failed");
    lua_pushinteger(L, (lua_Integer)s.in_flight);   lua_setfield(L, -2, "in_flight");
    lua_pushinteger(L, (lua_Integer)s.queue_depth); lua_setfield(L, -2, "queue_depth");
    return 1;
}

// @lua ez.debug.sd_remount() -> boolean
// @brief Force SDManager::remount(), returning success
// @description Test-only hook: triggers SD.end() + SD.begin() under
// the SDManager lock, the same path openWithRetry takes after a
// failed open. Used to exercise the post-MSC-desync recovery code
// without actually plugging into a host. Returns false if the card
// is genuinely gone or busy.
// @example
// assert(ez.debug.sd_remount())
// @end
LUA_FUNCTION(l_debug_sd_remount) {
    bool ok = SDManager::remount();
    lua_pushboolean(L, ok);
    return 1;
}

// @lua ez.debug.heap() -> { free, free_psram, largest_free, largest_free_psram, min_free }
// @brief Heap-pressure snapshot for the test suite
// @description Captures the same numbers ez.system.get_free_heap /
// get_free_psram return, plus the largest contiguous free block in
// each heap (useful for spotting fragmentation independently of
// total-free) and the all-time minimum free heap since boot
// (esp_get_minimum_free_heap_size). Tests use this to fail loudly
// when a regression burns memory across runs.
// @example
// local before = ez.debug.heap()
// run_thing()
// local after = ez.debug.heap()
// assert(after.free > before.free - 8192, "leaked > 8 KiB")
// @end
LUA_FUNCTION(l_debug_heap) {
    lua_newtable(L);
    lua_pushinteger(L, (lua_Integer)heap_caps_get_free_size(MALLOC_CAP_INTERNAL));
    lua_setfield(L, -2, "free");
    lua_pushinteger(L, (lua_Integer)heap_caps_get_free_size(MALLOC_CAP_SPIRAM));
    lua_setfield(L, -2, "free_psram");
    lua_pushinteger(L, (lua_Integer)heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL));
    lua_setfield(L, -2, "largest_free");
    lua_pushinteger(L, (lua_Integer)heap_caps_get_largest_free_block(MALLOC_CAP_SPIRAM));
    lua_setfield(L, -2, "largest_free_psram");
    lua_pushinteger(L, (lua_Integer)esp_get_minimum_free_heap_size());
    lua_setfield(L, -2, "min_free");
    return 1;
}

// @lua ez.debug.lua_mem_limit(extra_bytes) -> integer
// @brief Cap the Lua heap to test out-of-memory handling
// @description Test-only. Caps the Lua heap at its current size plus
// extra_bytes; any allocation that would grow it further fails, as if
// PSRAM were full. Pass nil or 0 to remove the cap. The cap is not
// persisted, so a reboot always clears it. Used by the device tests to
// check that a large async result reaches the waiting coroutine as
// nil, "out of memory" instead of aborting the firmware.
// @param extra_bytes Headroom above current use, or nil/0 to clear
// @return The cap now in force in bytes (0 = none)
// @example
// ez.debug.lua_mem_limit(32 * 1024)
// local data, err = async_read("/sd/big.bin")  -- nil, "out of memory"
// ez.debug.lua_mem_limit(nil)
// @end
LUA_FUNCTION(l_debug_lua_mem_limit) {
    lua_Integer extra = luaL_optinteger(L, 1, 0);
    size_t limit = 0;
    if (extra > 0) limit = LuaRuntime::instance().getMemoryUsed() + (size_t)extra;
    LuaRuntime::instance().setMemoryLimit(limit);
    lua_pushinteger(L, (lua_Integer)limit);
    return 1;
}

// @lua ez.debug.last_panic() -> { reset_reason, coredump_present, coredump_size }
// @brief One-shot read of reset reason + coredump partition state
// @description Shorthand for `ez.system.get_reset_reason()` paired
// with `ez.system.coredump_status()`. The test suite calls this once
// per test (after exercising suspect code) so the assertion `not
// last_panic().coredump_present` can detect a crash that the device
// has already rebooted from. `reset_reason` strings match
// `ez.system.get_reset_reason()`.
// @example
// local p = ez.debug.last_panic()
// assert(p.reset_reason ~= "panic" and not p.coredump_present)
// @end
LUA_FUNCTION(l_debug_last_panic) {
    lua_newtable(L);

    const char* name = "unknown";
    switch (esp_reset_reason()) {
        case ESP_RST_POWERON:    name = "power_on"; break;
        case ESP_RST_EXT:        name = "external"; break;
        case ESP_RST_SW:         name = "software"; break;
        case ESP_RST_PANIC:      name = "panic"; break;
        case ESP_RST_INT_WDT:    name = "int_wdt"; break;
        case ESP_RST_TASK_WDT:   name = "task_wdt"; break;
        case ESP_RST_WDT:        name = "wdt"; break;
        case ESP_RST_DEEPSLEEP:  name = "deepsleep"; break;
        case ESP_RST_BROWNOUT:   name = "brownout"; break;
        case ESP_RST_SDIO:       name = "sdio"; break;
        case ESP_RST_USB:       name = "usb"; break;
        case ESP_RST_JTAG:      name = "jtag"; break;
        case ESP_RST_EFUSE:     name = "efuse"; break;
        case ESP_RST_PWR_GLITCH: name = "power_glitch"; break;
        case ESP_RST_CPU_LOCKUP: name = "cpu_lockup"; break;
        default: break;
    }
    lua_pushstring(L, name);
    lua_setfield(L, -2, "reset_reason");

    size_t addr = 0, size = 0;
    esp_err_t rc = esp_core_dump_image_get(&addr, &size);
    bool present = (rc == ESP_OK && size > 0);
    lua_pushboolean(L, present);
    lua_setfield(L, -2, "coredump_present");
    lua_pushinteger(L, (lua_Integer)size);
    lua_setfield(L, -2, "coredump_size");

    return 1;
}

// @lua ez.debug.backlight_probe(ms) -> table
// @brief Sample the backlight pin (GPIO42) for ms milliseconds and report the PWM it sees
// @description Test-only. Busy-polls the pad level, so the loop task stalls for
// the sample window. Returns LEDC duty/freq readback plus the measured period,
// high time and edge count, for checking the backlight without seeing the screen.
// The AW9364 EN pin must be static (rising = 0) except while brightness changes.
// @param ms  Sample window, 1..200 ms (default 20)
// @return { rising, level, high_us, total_us, min_low_us, max_low_us, min_high_us, max_high_us }
// @end
LUA_FUNCTION(l_debug_backlight_probe) {
    int ms = luaL_optinteger(L, 1, 20);
    if (ms < 1) ms = 1;
    if (ms > 200) ms = 200;
    gpio_input_enable(GPIO_NUM_42);
    const uint32_t bit = 1u << (42 - 32);
    int64_t start = esp_timer_get_time(), now = start, edge = start;
    int64_t end = start + (int64_t)ms * 1000;
    bool level = REG_READ(GPIO_IN1_REG) & bit;
    int64_t high = 0;
    int rising = 0;
    int64_t minLow = INT64_MAX, maxLow = 0, minHigh = INT64_MAX, maxHigh = 0;
    bool first = true;
    while (now < end) {
        bool l = REG_READ(GPIO_IN1_REG) & bit;
        now = esp_timer_get_time();
        if (l != level) {
            int64_t span = now - edge;
            if (level) high += span;
            if (!first) {
                if (level) { if (span < minHigh) minHigh = span; if (span > maxHigh) maxHigh = span; }
                else { if (span < minLow) minLow = span; if (span > maxLow) maxLow = span; }
            }
            if (!level) ++rising;
            first = false;
            level = l;
            edge = now;
        }
    }
    if (level) high += now - edge;
    lua_newtable(L);
    lua_pushinteger(L, rising); lua_setfield(L, -2, "rising");
    lua_pushinteger(L, (lua_Integer)high); lua_setfield(L, -2, "high_us");
    lua_pushinteger(L, (lua_Integer)(now - start)); lua_setfield(L, -2, "total_us");
    lua_pushinteger(L, minLow == INT64_MAX ? -1 : (lua_Integer)minLow); lua_setfield(L, -2, "min_low_us");
    lua_pushinteger(L, (lua_Integer)maxLow); lua_setfield(L, -2, "max_low_us");
    lua_pushinteger(L, minHigh == INT64_MAX ? -1 : (lua_Integer)minHigh); lua_setfield(L, -2, "min_high_us");
    lua_pushinteger(L, (lua_Integer)maxHigh); lua_setfield(L, -2, "max_high_us");
    lua_pushboolean(L, level); lua_setfield(L, -2, "level");
    return 1;
}

// @lua ez.debug.crash(kind) -> nil
// @brief Reset the device the way a firmware fault would (test-only)
// @description Lets the on-device tests check crash recovery, such as
// the UI restore service and its crash-loop guard. "panic" calls
// abort(), which ESP-IDF reports as reset reason "panic". "wdt" spins
// with interrupts disabled until the interrupt watchdog resets the chip
// (reset reason "int_wdt"; the task watchdog does not watch the loop
// task, so a plain busy loop would hang forever). Never returns. Not
// for app code.
// @param kind  "panic" (default) or "wdt"
// @end
LUA_FUNCTION(l_debug_crash) {
    const char* kind = luaL_optstring(L, 1, "panic");
    Serial.flush();
    delay(50);
    if (strcmp(kind, "wdt") == 0) {
        portDISABLE_INTERRUPTS();
        for (;;) { }
    }
    abort();
    return 0;
}

// Blocks taken by ez.debug.squeeze_internal(), freed by release_internal().
static void* g_squeezed[64];
static int g_squeezedCount = 0;

// @lua ez.debug.squeeze_internal(target) -> integer
// @brief Allocate internal RAM until its largest free block is below target (test-only)
// @description Simulates internal-heap exhaustion so tests can check that
// file opens fail with an error instead of aborting (issue #559). Takes
// the largest free internal block repeatedly, up to 64 blocks, until the
// largest remaining block is smaller than `target` bytes. Always call
// ez.debug.release_internal() in the same Lua chunk: WiFi, BLE and the
// display need that RAM. Not for app code.
// @param target  Stop once the largest free internal block is below this
// @return Largest free internal block after squeezing
// @end
LUA_FUNCTION(l_debug_squeeze_internal) {
    size_t target = (size_t)luaL_checkinteger(L, 1);
    const uint32_t caps = MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT;
    while (g_squeezedCount < 64) {
        size_t largest = heap_caps_get_largest_free_block(caps);
        if (largest < target) break;
        // Leave target-1 bytes in this block so the result lands just
        // below the threshold rather than at zero.
        size_t take = largest - (target > 64 ? target - 64 : 0);
        void* p = heap_caps_malloc(take, caps);
        if (!p) break;
        g_squeezed[g_squeezedCount++] = p;
    }
    lua_pushinteger(L, (lua_Integer)heap_caps_get_largest_free_block(caps));
    return 1;
}

// @lua ez.debug.release_internal() -> integer
// @brief Free the blocks taken by ez.debug.squeeze_internal (test-only)
// @return Number of blocks freed
// @end
LUA_FUNCTION(l_debug_release_internal) {
    int n = g_squeezedCount;
    while (g_squeezedCount > 0) heap_caps_free(g_squeezed[--g_squeezedCount]);
    lua_pushinteger(L, n);
    return 1;
}

static const luaL_Reg debug_funcs[] = {
    {"crash",         l_debug_crash},
    {"squeeze_internal", l_debug_squeeze_internal},
    {"release_internal", l_debug_release_internal},
    {"backlight_probe", l_debug_backlight_probe},
    {"asyncio_stats", l_debug_asyncio_stats},
    {"sd_remount",    l_debug_sd_remount},
    {"heap",          l_debug_heap},
    {"last_panic",    l_debug_last_panic},
    {"lua_mem_limit", l_debug_lua_mem_limit},
    {nullptr, nullptr},
};

namespace debug_bindings {

void registerBindings(lua_State* L) {
    lua_register_module(L, "debug", debug_funcs);
    Serial.println("[debug_bindings] Registered ez.debug.*");
}

}  // namespace debug_bindings
