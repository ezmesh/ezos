// ez.bench.* -- micro-benchmark + boot profiling harness used by the
// on-device test suite (tools/remote/tests/test_benchmarks.py and
// test_boot_profile.py). Same trust model as ez.debug.* -- test-only
// scaffolding, not part of the public Lua API.
//
// Scenarios are registered in a static array below. Each scenario's
// `run()` does ONE iteration; the framework wraps it in a loop, samples
// micros() before and after each call, and computes summary stats
// (min/max/mean/p50/p95) plus a full samples array for the caller.
//
// This first cut ships 4 crypto/hash scenarios. Issue #62 enumerates 12
// total; the rest (map.tile_inflate, display.draw_text, display.full_flush,
// storage.sd_read_4k, storage.sd_write_4k, mesh.packet_encode,
// async.file_read_64k, markdown.render, lua.gc_step) are deferred -- they
// have side effects or fixture requirements (SD card present, map archive
// staged, etc.) that would balloon the diff. Adding more is a one-line
// Scenario struct + a single static `run` function.

// @module ez.bench
// @brief Test-only micro-benchmark and boot profiling harness.
// @description
//   Runs registered scenarios under timing (micros()) and reports
//   min/max/mean/p50/p95 plus the raw samples. Boot profile markers are
//   recorded by bootProfileMark() in setup() and by ez.bench.mark() from
//   Lua; ez.bench.boot_profile() returns the timeline. Intended for use
//   by tools/remote/tests only -- same trust model as ez.debug.*.
// @end

#include "bench_bindings.h"
#include "../../hardware/contour_field.h"
#include <esp_heap_caps.h>
#include "esp_pm.h"
#include <stdio.h>
#include "../lua_bindings.h"
#include "../../loop_pacer.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "../../boot_splash.h"
#include "../../boot_profile.h"
#include "../embedded_scripts.h"

#include <Arduino.h>
#include <esp_heap_caps.h>

#include <cstdlib>
#include <cstring>

#include "../../util/ez_crypto.h"

#include <Ed25519.h>

extern "C" {
#include <lualib.h>
#include <lauxlib.h>
}

// ---------------------------------------------------------------------------
// Scenario fixtures (one-time setup, reused across iterations)
// ---------------------------------------------------------------------------

namespace {

// Ed25519 fixtures. Seeded lazily so device-without-mesh builds still
// produce valid keypairs without depending on global construction order.
struct Ed25519Fixture {
    bool initialized = false;
    uint8_t publicKey[32];
    uint8_t privateKey[32];  // rweather/Crypto API takes a 32-byte seed
    uint8_t message[64];
    uint8_t signature[64];
};

Ed25519Fixture g_ed25519;

void ensureEd25519Fixture() {
    if (g_ed25519.initialized) return;
    // Deterministic message so verify benchmarks always have a valid
    // signature to check (we sign it once during setup).
    for (size_t i = 0; i < sizeof(g_ed25519.message); ++i) {
        g_ed25519.message[i] = (uint8_t)(i * 7 + 1);
    }
    // Generate a dedicated keypair for the benchmark so we don't depend
    // on Identity's internal 32+32 private key layout (Identity's sign
    // API doesn't expose the raw 32-byte seed that Ed25519::sign wants).
    // Esp-random under the hood -- fine for non-replay-sensitive bench
    // fixture material.
    Ed25519::generatePrivateKey(g_ed25519.privateKey);
    Ed25519::derivePublicKey(g_ed25519.publicKey, g_ed25519.privateKey);
    Ed25519::sign(g_ed25519.signature, g_ed25519.privateKey, g_ed25519.publicKey,
                  g_ed25519.message, sizeof(g_ed25519.message));
    g_ed25519.initialized = true;
}

// AES-128-ECB fixture. 16-byte key, 256-byte ciphertext (16 blocks).
struct AesFixture {
    bool initialized = false;
    ezcrypto::Aes128Key* key = nullptr;  // lives for the rest of the boot
    uint8_t ciphertext[256];
    uint8_t plaintext[256];
};

AesFixture g_aes;

void ensureAesFixture() {
    if (g_aes.initialized) return;
    // Deterministic key + plaintext, then encrypt once so we have valid
    // ciphertext to decrypt repeatedly. The benchmark itself only
    // measures the decrypt path -- encrypt + setkey land in setup.
    uint8_t key[16];
    for (size_t i = 0; i < 16; ++i) key[i] = (uint8_t)(0xA0 + i);
    uint8_t pt[256];
    for (size_t i = 0; i < sizeof(pt); ++i) pt[i] = (uint8_t)(i & 0xFF);

    g_aes.key = new ezcrypto::Aes128Key(key);
    g_aes.key->encrypt(pt, g_aes.ciphertext, sizeof(pt));
    g_aes.initialized = true;
}

// SHA-256 fixture. 1 KiB of deterministic data.
struct ShaFixture {
    bool initialized = false;
    uint8_t buffer[1024];
};

ShaFixture g_sha;

void ensureShaFixture() {
    if (g_sha.initialized) return;
    for (size_t i = 0; i < sizeof(g_sha.buffer); ++i) {
        g_sha.buffer[i] = (uint8_t)((i * 31 + 7) & 0xFF);
    }
    g_sha.initialized = true;
}

// ---------------------------------------------------------------------------
// Scenarios
// ---------------------------------------------------------------------------

void scenario_ed25519_sign() {
    uint8_t sig[64];
    Ed25519::sign(sig, g_ed25519.privateKey, g_ed25519.publicKey,
                  g_ed25519.message, sizeof(g_ed25519.message));
    // Force the compiler to keep the sig; volatile read.
    asm volatile("" :: "r"(sig[0]));
}

void scenario_ed25519_verify() {
    bool ok = Ed25519::verify(g_ed25519.signature, g_ed25519.publicKey,
                              g_ed25519.message, sizeof(g_ed25519.message));
    asm volatile("" :: "r"(ok));
}

void scenario_aes_decrypt() {
    uint8_t out[256];
    g_aes.key->decrypt(g_aes.ciphertext, out, sizeof(g_aes.ciphertext));
    asm volatile("" :: "r"(out[0]));
}

void scenario_sha256_1k() {
    uint8_t hash[32];
    ezcrypto::sha256(g_sha.buffer, sizeof(g_sha.buffer), hash);
    asm volatile("" :: "r"(hash[0]));
}

// Contour wallpaper field generator (contour_field.cpp) into PSRAM buffers
// allocated once, i.e. the boot-time cost without the allocation.
struct ContourFixture {
    uint32_t* out = nullptr;
    float* scratch = nullptr;
};
ContourFixture g_contour;

void ensureContourFixture() {
    if (!g_contour.out)
        g_contour.out = (uint32_t*)heap_caps_malloc(4 * contour_field::W * contour_field::H, MALLOC_CAP_SPIRAM);
    if (!g_contour.scratch)
        g_contour.scratch = (float*)heap_caps_malloc(sizeof(float) * contour_field::kScratchFloats, MALLOC_CAP_SPIRAM);
}

void scenario_contour_field() {
    if (g_contour.out && g_contour.scratch) contour_field::generate(g_contour.out, g_contour.scratch);
}

struct Scenario {
    const char* name;
    const char* description;
    void (*setup)();
    void (*run)();
};

// Embedded Lua inflate (issue #390): the per-require cost of
// embedded_lua::load_script() without luaL_loadbuffer. "inflate_screen" is a
// typical module, "all" inflates every embedded module once.
void scenario_lua_inflate_one() {
    free(embedded_lua::load_script("$ezui/screen.lua"));
}

void scenario_lua_inflate_all() {
    for (size_t i = 0; i < embedded_lua::get_script_count(); i++)
        free(embedded_lua::load_script(embedded_lua::get_script_path(i)));
}

void noSetup() {}

const Scenario kScenarios[] = {
    {"lua.inflate_screen",       "Inflate embedded $ezui/screen.lua",   noSetup,              scenario_lua_inflate_one},
    {"lua.inflate_all",          "Inflate every embedded Lua module",   noSetup,              scenario_lua_inflate_all},
    {"crypto.ed25519_sign",      "Ed25519 sign of a 64-byte payload",   ensureEd25519Fixture, scenario_ed25519_sign},
    {"crypto.ed25519_verify",    "Ed25519 verify of a 64-byte payload", ensureEd25519Fixture, scenario_ed25519_verify},
    {"crypto.aes_decrypt_128_ecb", "AES-128-ECB decrypt of 256 bytes",  ensureAesFixture,     scenario_aes_decrypt},
    {"display.contour_field",    "Contour wallpaper field generation (PSRAM)", ensureContourFixture, scenario_contour_field},
    {"crypto.sha256_1k",         "SHA-256 of a 1 KiB buffer",           ensureShaFixture,     scenario_sha256_1k},
};
const size_t kScenarioCount = sizeof(kScenarios) / sizeof(kScenarios[0]);

const Scenario* findScenario(const char* name) {
    for (size_t i = 0; i < kScenarioCount; ++i) {
        if (strcmp(kScenarios[i].name, name) == 0) return &kScenarios[i];
    }
    return nullptr;
}

// Lua-style comparator for qsort'ing samples.
int cmp_u32(const void* a, const void* b) {
    uint32_t av = *(const uint32_t*)a;
    uint32_t bv = *(const uint32_t*)b;
    if (av < bv) return -1;
    if (av > bv) return 1;
    return 0;
}

// Run a scenario `iterations` times, write summary stats and samples to
// the table on top of the Lua stack. Returns nothing (assumes a table
// is already on the stack at the top -- caller created it).
// On allocation failure, sets fields to 0 / empty.
void runScenarioToTable(lua_State* L, const Scenario& s, int iterations) {
    if (iterations < 1) iterations = 1;
    if (iterations > 1000) iterations = 1000;

    // Heap-alloc the samples buffer -- ESP-IDF stacks are tight,
    // especially for the Lua coroutine that called us. 1000 * 4 bytes =
    // 4 KiB worst case; pull it from PSRAM where the rest of Lua lives.
    uint32_t* samples = (uint32_t*)heap_caps_malloc(
        sizeof(uint32_t) * iterations,
        MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    if (samples == nullptr) {
        samples = (uint32_t*)heap_caps_malloc(sizeof(uint32_t) * iterations,
                                              MALLOC_CAP_8BIT);
    }
    if (samples == nullptr) {
        lua_pushinteger(L, 0); lua_setfield(L, -2, "min_us");
        lua_pushinteger(L, 0); lua_setfield(L, -2, "max_us");
        lua_pushinteger(L, 0); lua_setfield(L, -2, "mean_us");
        lua_pushinteger(L, 0); lua_setfield(L, -2, "p50_us");
        lua_pushinteger(L, 0); lua_setfield(L, -2, "p95_us");
        lua_pushinteger(L, 0); lua_setfield(L, -2, "iterations");
        lua_newtable(L); lua_setfield(L, -2, "samples");
        lua_pushstring(L, "alloc failed"); lua_setfield(L, -2, "error");
        return;
    }

    if (s.setup) s.setup();

    // Pre-touch the scenario once to warm caches / fixture lazy-init so
    // the first measured iteration isn't dominated by setup tail.
    s.run();

    for (int i = 0; i < iterations; ++i) {
        uint32_t t0 = micros();
        s.run();
        uint32_t t1 = micros();
        // micros() wraps every ~71 minutes; subtracting unsigned is
        // wrap-safe.
        samples[i] = t1 - t0;
    }

    // Stats. min / max / mean computed before sort to keep samples in
    // their original (chronological) order for the caller's "samples"
    // field. Then sort a copy for percentile.
    uint64_t sum = 0;
    uint32_t mn = samples[0];
    uint32_t mx = samples[0];
    for (int i = 0; i < iterations; ++i) {
        sum += samples[i];
        if (samples[i] < mn) mn = samples[i];
        if (samples[i] > mx) mx = samples[i];
    }
    uint32_t mean = (uint32_t)(sum / iterations);

    // Sort a copy for percentiles. Use a separate buffer so we can hand
    // back the original chronological array.
    uint32_t* sorted = (uint32_t*)heap_caps_malloc(
        sizeof(uint32_t) * iterations,
        MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    if (sorted == nullptr) {
        sorted = (uint32_t*)heap_caps_malloc(sizeof(uint32_t) * iterations,
                                             MALLOC_CAP_8BIT);
    }
    uint32_t p50 = mean;
    uint32_t p95 = mx;
    if (sorted != nullptr) {
        memcpy(sorted, samples, sizeof(uint32_t) * iterations);
        qsort(sorted, iterations, sizeof(uint32_t), cmp_u32);
        // Nearest-rank percentile: ceil(p/100 * N) - 1 (0-indexed).
        int idx50 = (int)(((50 * iterations) + 99) / 100) - 1;
        int idx95 = (int)(((95 * iterations) + 99) / 100) - 1;
        if (idx50 < 0) idx50 = 0;
        if (idx95 < 0) idx95 = 0;
        if (idx50 >= iterations) idx50 = iterations - 1;
        if (idx95 >= iterations) idx95 = iterations - 1;
        p50 = sorted[idx50];
        p95 = sorted[idx95];
        heap_caps_free(sorted);
    }

    lua_pushinteger(L, (lua_Integer)mn);    lua_setfield(L, -2, "min_us");
    lua_pushinteger(L, (lua_Integer)mx);    lua_setfield(L, -2, "max_us");
    lua_pushinteger(L, (lua_Integer)mean);  lua_setfield(L, -2, "mean_us");
    lua_pushinteger(L, (lua_Integer)p50);   lua_setfield(L, -2, "p50_us");
    lua_pushinteger(L, (lua_Integer)p95);   lua_setfield(L, -2, "p95_us");
    lua_pushinteger(L, (lua_Integer)iterations); lua_setfield(L, -2, "iterations");

    // samples = { ... }
    lua_newtable(L);
    for (int i = 0; i < iterations; ++i) {
        lua_pushinteger(L, (lua_Integer)samples[i]);
        lua_rawseti(L, -2, i + 1);
    }
    lua_setfield(L, -2, "samples");

    heap_caps_free(samples);
}

}  // namespace

// ---------------------------------------------------------------------------
// Lua bindings
// ---------------------------------------------------------------------------

// @lua ez.bench.list() -> array of { name, description }
// @brief Return every registered benchmark scenario
// @description Each entry is `{ name = "<scenario>", description = "<one-line>" }`.
// Test harnesses iterate this to discover what's available without
// hard-coding the scenario list.
// @example
// for _, s in ipairs(ez.bench.list()) do
//   print(s.name, s.description)
// end
// @end
LUA_FUNCTION(l_bench_list) {
    lua_newtable(L);
    for (size_t i = 0; i < kScenarioCount; ++i) {
        lua_newtable(L);
        lua_pushstring(L, kScenarios[i].name);
        lua_setfield(L, -2, "name");
        lua_pushstring(L, kScenarios[i].description);
        lua_setfield(L, -2, "description");
        lua_rawseti(L, -2, (lua_Integer)(i + 1));
    }
    return 1;
}

// @lua ez.bench.run(name, iterations?) -> { min_us, max_us, mean_us, p50_us, p95_us, samples, iterations }
// @brief Run a single scenario `iterations` times and report stats
// @description Iterations defaults to 50, clamped to [1, 1000]. Returns
// nil + "unknown scenario" on a misspelled name. `samples` is an array of
// per-iteration measurements in chronological order; percentiles are
// computed nearest-rank on a sorted copy.
// @param name  Scenario name from ez.bench.list()
// @param iterations  Number of measured runs (1..1000, default 50)
// @return Stats table, or nil + error string
// @example
// local r = ez.bench.run("crypto.sha256_1k", 100)
// print(string.format("p95=%dus mean=%dus", r.p95_us, r.mean_us))
// @end
LUA_FUNCTION(l_bench_run) {
    const char* name = luaL_checkstring(L, 1);
    int iterations = (int)luaL_optintegerdefault(L, 2, 50);
    const Scenario* s = findScenario(name);
    if (s == nullptr) {
        lua_pushnil(L);
        lua_pushfstring(L, "unknown scenario: %s", name);
        return 2;
    }
    lua_newtable(L);
    runScenarioToTable(L, *s, iterations);
    return 1;
}

// @lua ez.bench.run_all(iterations?) -> { [name] = stats, ... }
// @brief Run every registered scenario and return a name -> stats map
// @description Convenience for the test harness; equivalent to calling
// ez.bench.run(name, iterations) for each scenario.
// @param iterations  Number of measured runs per scenario (default 50)
// @return Table keyed by scenario name with per-scenario stats tables
// @example
// local all = ez.bench.run_all(50)
// for name, stats in pairs(all) do print(name, stats.p95_us) end
// @end
LUA_FUNCTION(l_bench_run_all) {
    int iterations = (int)luaL_optintegerdefault(L, 1, 50);
    lua_newtable(L);
    for (size_t i = 0; i < kScenarioCount; ++i) {
        lua_newtable(L);
        runScenarioToTable(L, kScenarios[i], iterations);
        lua_setfield(L, -2, kScenarios[i].name);
    }
    return 1;
}

// @lua ez.bench.mark(name) -> nil
// @brief Append a boot-profile marker
// @description Records the given name in the boot-profile ring buffer
// alongside the current millis(). Name is truncated to 31 chars + NUL.
// Used by lua/boot.lua to mark service-init checkpoints; available to
// other code too if you want to time something across reboot.
// @param name  Short label (truncated to 31 chars)
// @example
// ez.bench.mark("svc_contacts_done")
// @end
LUA_FUNCTION(l_bench_mark) {
    const char* name = luaL_checkstring(L, 1);
    bootProfileMark(name);
    // boot.lua marks double as progress notches for the animated splash
    // (no-op once the UI has flushed its first frame).
    boot_splash::tick(true);
    return 0;
}

// @lua ez.bench.boot_profile() -> array of { name, millis, free_internal }
// @brief Snapshot of every recorded boot-profile marker
// @description Entries are ordered by call time. The first entry is the
// earliest mark (typically `setup_start` in main.cpp). millis() values
// are uptime in milliseconds. Ring buffer is fixed at 64 entries; extras
// are silently dropped (oldest entries are the most valuable).
// @example
// for _, e in ipairs(ez.bench.boot_profile()) do
//   print(e.millis, e.name)
// end
// @end
LUA_FUNCTION(l_bench_boot_profile) {
    size_t count = 0;
    const BootPhase* entries = bootProfileEntries(&count);
    lua_newtable(L);
    for (size_t i = 0; i < count; ++i) {
        lua_newtable(L);
        lua_pushstring(L, entries[i].name);
        lua_setfield(L, -2, "name");
        lua_pushinteger(L, (lua_Integer)entries[i].millis);
        lua_setfield(L, -2, "millis");
        lua_pushinteger(L, (lua_Integer)entries[i].freeInternal);
        lua_setfield(L, -2, "free_internal");
        lua_rawseti(L, -2, (lua_Integer)(i + 1));
    }
    return 1;
}

// Idle-task run time per core at the last loop_stats reset, so busy %
// covers every task (radio, WiFi, async I/O), not only the loop task.
static uint32_t s_idleRunAtReset[2] = {0, 0};

static uint32_t idleRunTime(int core) {
    return (uint32_t)ulTaskGetIdleRunTimeCounterForCore(core);
}

// @lua ez.bench.loop_stats(reset) -> table
// @brief Main-loop pacing counters since the last reset (test-only)
// @description Counts loop() passes and the time each pass spent working
// versus blocked in the idle wait (issue #308), plus per-core CPU busy
// percent from the FreeRTOS idle-task run time. Pass true to reset after
// reading. The run-time counter is 32-bit microseconds, so keep windows
// under an hour.
// @param reset  true to reset the counters after reading
// @return { window_ms, passes, passes_per_s, waits, busy_ms, waited_ms,
//   lua_passes, sleeps, light_sleeps, slept_pct, ls_block_usb/wifi/radio/pin/tbpoll, ls_block_lock (sleep waits kept short because a driver blocks sleep), usb_reattach (D+ re-attach pulses), ls_last_pin, wake_timer/gpio/other, sleep_asked_ms, scaling, low_clock_pct, clock_switches, pm_errors, skip_bus, skip_timer, loop_busy_pct, cpu0_busy_pct, cpu1_busy_pct, cpu_mhz, pacing,
//   sections = { remote, gps, touch, runtime, net, keys, lua, arm, kb_scan } (busy ms per part of loop(); arm and kb_scan run outside busy_ms) }
// @end
LUA_FUNCTION(l_bench_loop_stats) {
    bool reset = lua_toboolean(L, 1);
    loop_pacer::Stats st = loop_pacer::stats();
    int64_t nowUs = esp_timer_get_time();
    double windowUs = double(nowUs - (int64_t)st.since_us);
    if (windowUs < 1) windowUs = 1;
    lua_newtable(L);
    lua_pushinteger(L, (lua_Integer)(windowUs / 1000)); lua_setfield(L, -2, "window_ms");
    lua_pushinteger(L, st.passes); lua_setfield(L, -2, "passes");
    lua_pushnumber(L, st.passes * 1e6 / windowUs); lua_setfield(L, -2, "passes_per_s");
    lua_pushinteger(L, st.waits); lua_setfield(L, -2, "waits");
    lua_pushinteger(L, st.lua_passes); lua_setfield(L, -2, "lua_passes");
    lua_pushinteger(L, st.skip_bus); lua_setfield(L, -2, "skip_bus");
    lua_pushinteger(L, st.skip_timer); lua_setfield(L, -2, "skip_timer");
    lua_pushinteger(L, (lua_Integer)(st.busy_us / 1000)); lua_setfield(L, -2, "busy_ms");
    lua_pushinteger(L, (lua_Integer)(st.waited_us / 1000)); lua_setfield(L, -2, "waited_ms");
    lua_pushnumber(L, 100.0 * double(st.busy_us) / windowUs); lua_setfield(L, -2, "loop_busy_pct");
    for (int c = 0; c < 2; c++) {
        uint32_t idle = idleRunTime(c) - s_idleRunAtReset[c];
        double busy = 100.0 * (1.0 - double(idle) / windowUs);
        if (busy < 0) busy = 0;
        lua_pushnumber(L, busy);
        lua_setfield(L, -2, c == 0 ? "cpu0_busy_pct" : "cpu1_busy_pct");
    }
    lua_pushinteger(L, getCpuFrequencyMhz()); lua_setfield(L, -2, "cpu_mhz");
    lua_pushboolean(L, loop_pacer::enabled()); lua_setfield(L, -2, "pacing");
    lua_pushboolean(L, loop_pacer::scaling()); lua_setfield(L, -2, "scaling");
    lua_pushnumber(L, 100.0 * double(st.low_us) / windowUs); lua_setfield(L, -2, "low_clock_pct");
    lua_pushinteger(L, st.switches); lua_setfield(L, -2, "clock_switches");
    lua_pushinteger(L, st.pm_errors); lua_setfield(L, -2, "pm_errors");
    lua_pushinteger(L, st.sleeps); lua_setfield(L, -2, "sleeps");
    lua_pushinteger(L, st.light_sleeps); lua_setfield(L, -2, "light_sleeps");
    lua_pushinteger(L, st.ls_usb); lua_setfield(L, -2, "ls_block_usb");
    lua_pushinteger(L, st.ls_wifi); lua_setfield(L, -2, "ls_block_wifi");
    lua_pushinteger(L, st.ls_radio); lua_setfield(L, -2, "ls_block_radio");
    lua_pushinteger(L, st.ls_pin); lua_setfield(L, -2, "ls_block_pin");
    lua_pushinteger(L, st.ls_tbpoll); lua_setfield(L, -2, "ls_block_tbpoll");
    lua_pushinteger(L, st.ls_lock); lua_setfield(L, -2, "ls_block_lock");
    lua_pushinteger(L, st.usb_reattach); lua_setfield(L, -2, "usb_reattach");
    lua_pushinteger(L, st.ls_last_pin); lua_setfield(L, -2, "ls_last_pin");
    lua_pushinteger(L, st.wake_timer); lua_setfield(L, -2, "wake_timer");
    lua_pushinteger(L, st.wake_gpio); lua_setfield(L, -2, "wake_gpio");
    lua_pushinteger(L, st.wake_other); lua_setfield(L, -2, "wake_other");
    lua_pushinteger(L, st.last_other_cause); lua_setfield(L, -2, "last_other_cause");
    lua_pushinteger(L, st.sleep_errors); lua_setfield(L, -2, "sleep_errors");
    lua_pushinteger(L, st.last_sleep_err); lua_setfield(L, -2, "last_sleep_err");
    lua_pushinteger(L, (lua_Integer)(st.asked_us / 1000)); lua_setfield(L, -2, "sleep_asked_ms");
    lua_pushnumber(L, 100.0 * double(st.slept_us) / windowUs); lua_setfield(L, -2, "slept_pct");
    // Busy ms per loop() section over the window.
    lua_newtable(L);
    for (uint8_t i = 0; i < loop_pacer::kSectionCount; i++) {
        lua_pushnumber(L, double(st.section_us[i]) / 1000.0);
        lua_setfield(L, -2, loop_pacer::sectionName(i));
    }
    lua_setfield(L, -2, "sections");
    if (reset) {
        loop_pacer::resetStats();
        for (int c = 0; c < 2; c++) s_idleRunAtReset[c] = idleRunTime(c);
    }
    return 1;
}

// @lua ez.bench.loop_pacing(on) -> boolean
// @brief Switch main-loop pacing on or off (test-only, not persisted)
// @description Off restores the old spin loop so before/after numbers can
// be taken on one build. Returns the new state; no argument just reads it.
// @param on  true to pace (default at boot), false to spin
// @return Whether pacing is on
// @end
LUA_FUNCTION(l_bench_loop_pacing) {
    if (!lua_isnoneornil(L, 1)) loop_pacer::setEnabled(lua_toboolean(L, 1));
    lua_pushboolean(L, loop_pacer::enabled());
    return 1;
}

// @lua ez.bench.micros() -> integer
// @brief Microseconds since boot (esp_timer), for profiling Lua (test-only)
// @return Microseconds since boot
// @end
LUA_FUNCTION(l_bench_micros) {
    lua_pushinteger(L, (lua_Integer)esp_timer_get_time());
    return 1;
}

// @lua ez.bench.usb_reattach()
// @brief Make the USB host see the device unplug and replug
// @description Test hook for the recovery loop_pacer runs by itself when
// light sleep made the host give up on the serial port: D+ is pulled low
// for 100 ms, then released. The serial port disappears on the host for a
// moment and comes back; the call returns before that happens.
// @end
LUA_FUNCTION(l_bench_usb_reattach) {
    loop_pacer::usbReattachNow();
    return 0;
}

// @lua ez.bench.light_sleep_ignore_usb(ms)
// @brief Treat USB as disconnected for ms milliseconds (test-only)
// @description Lets the light-sleep path run while the remote tool is
// attached. The USB link stops while the CPU sleeps and the host may give
// up on the port, so keep it short. If the host is gone when the time is
// over (or after a call with 0), the firmware pulls D+ low for 100 ms,
// which makes the host enumerate the device again.
// @param ms  Duration, capped at 30000
// @end
LUA_FUNCTION(l_bench_light_sleep_ignore_usb) {
    lua_Integer ms = luaL_checkinteger(L, 1);
    if (ms < 0) ms = 0;
    if (ms > 30000) ms = 30000;
    loop_pacer::ignoreUsbFor(uint32_t(ms));
    return 0;
}

// @lua ez.bench.pm_dump() -> string
// @brief esp_pm lock and time-in-mode report (test-only)
// @description Text from esp_pm_dump_locks(): every power-management lock
// with its holder count and, with CONFIG_PM_PROFILING, how long the chip
// spent in each mode (CPU_MAX / APB_MAX / APB_MIN / sleep) since boot.
// @return The report, or an error string if it could not be captured
// @end
LUA_FUNCTION(l_bench_pm_dump) {
    char* buf = nullptr;
    size_t len = 0;
    FILE* f = open_memstream(&buf, &len);
    if (!f) {
        lua_pushstring(L, "open_memstream failed");
        return 1;
    }
    esp_pm_dump_locks(f);
    fclose(f);
    lua_pushlstring(L, buf ? buf : "", len);
    free(buf);
    return 1;
}

static const luaL_Reg bench_funcs[] = {
    {"pm_dump",      l_bench_pm_dump},
    {"light_sleep_ignore_usb", l_bench_light_sleep_ignore_usb},
    {"usb_reattach",           l_bench_usb_reattach},
    {"micros",       l_bench_micros},
    {"loop_stats",   l_bench_loop_stats},
    {"loop_pacing",  l_bench_loop_pacing},
    {"list",         l_bench_list},
    {"run",          l_bench_run},
    {"run_all",      l_bench_run_all},
    {"mark",         l_bench_mark},
    {"boot_profile", l_bench_boot_profile},
    {nullptr, nullptr},
};

namespace bench_bindings {

void registerBindings(lua_State* L) {
    lua_register_module(L, "bench", bench_funcs);
    Serial.println("[bench_bindings] Registered ez.bench.*");
}

}  // namespace bench_bindings
