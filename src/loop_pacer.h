#pragma once

#include <stdint.h>

// Main-loop pacing (issue #308).
//
// loop() used to spin straight back into the next pass even when the
// pass found nothing to do. The pacer lets loop() block for a short,
// bounded time instead: the Lua main_loop returns how long it can wait
// (0 = run again now), loop() clamps that to the next Lua timer and to
// kMaxWaitMs, and blocks the loop task on a FreeRTOS task notification.
// While the loop task is blocked the idle task runs, so the core sits
// in WAITI instead of executing Lua. Between Lua deadlines loop() also
// skips main_loop itself unless noteWork(), a queued key or a queued bus
// message says Lua has something to look at.
//
// Anything that delivers work for the loop can call wake() to end the
// wait early. Today that is USB serial RX (so the remote tool sees no
// added latency); keyboard and touch are still polled once per pass,
// which bounds their added latency to kMaxWaitMs.
namespace loop_pacer {

// Upper bound on one wait. Keyboard and touch are polled once per pass,
// so this is also the worst-case added input latency.
constexpr uint32_t kMaxWaitMs = 10;

// Remember the loop task and hook USB serial RX as a wake source. Call
// once from setup(), after Serial.begin().
void begin();

// End the current wait early. Safe from any task (not from an ISR).
void wake();

// Block the calling (loop) task for up to `ms` milliseconds, or until
// wake() is called. Returns immediately for ms == 0 or when pacing is
// disabled.
void wait(uint32_t ms);

// Record one loop() pass: busy_us is the time the pass spent working,
// waited_us the time it then spent blocked in wait().
void recordPass(uint32_t busy_us, uint32_t waited_us, bool ranLua);

// Note that Lua-visible work happened outside main_loop (a timer or bus
// callback ran, an async result or HTTP response resumed a coroutine, a
// remote-control request ran Lua). loop() then runs main_loop this pass
// even if its deadline has not come, so state those callbacks changed
// (screen.dirty, set_state) is drawn without delay.
void noteWork();

// Return and clear the work flag.
bool takeWork();

// Test-only switch (ez.bench.loop_pacing). Pacing is on by default; off
// restores the old spin-loop so before/after can be measured on one build.
void setEnabled(bool on);
bool enabled();

// Why a pass that Lua reported idle still did not wait.
enum class Skip { Bus, Timer };
void noteSkip(Skip why);

struct Stats {
    uint32_t skip_bus;    // bus messages were already queued
    uint32_t skip_timer;  // a Lua timer or deferred coroutine was due
    uint32_t passes;
    uint32_t lua_passes;  // passes that ran the Lua main_loop
    uint32_t waits;      // passes that blocked for at least one tick
    uint64_t busy_us;
    uint64_t waited_us;
    uint64_t since_us;   // esp_timer time when the counters were reset
};

Stats stats();
void resetStats();

}  // namespace loop_pacer
