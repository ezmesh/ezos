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

// CPU clock scaling (issue #309). begin() configures esp_pm dynamic
// frequency scaling with min kLowMhz. FreeRTOS then runs a core at the
// configured max whenever it executes a non-idle task and drops to
// kLowMhz while both cores idle. The pacer moves that max: kHighMhz while
// boosted, kLowMhz otherwise. APB stays at 80 MHz in every mode, so SPI
// (display, LoRa, SD), I2C, UART, USB serial, esp_timer and WiFi run
// unchanged. Policy: boost() raises the max to kHighMhz for kBoostMs;
// wait() lowers it before blocking once no boost is pending. loop()
// boosts on input and whenever main_loop did work (drew a frame, read a
// key, or a continuous screen is on top).
constexpr uint32_t kHighMhz = 240;
constexpr uint32_t kLowMhz = 80;
constexpr uint32_t kBoostMs = 500;
void boost();

// Switch clock scaling on or off (pref `cpu_idle_low`, default on). Off
// keeps the CPU at kHighMhz.
void setScaling(bool on);
bool scaling();

// Light sleep while idle (issue #309, step 2), off by default.
//
// Lua (ezui.screen) calls setLightSleepWindow(true) only while the pref
// `light_sleep` is on, the panel is off (idle stage 3, backlight 0), GPS
// is disabled and no audio is playing or recording. wait() then light-
// sleeps instead of blocking, if also: USB is not connected to a host
// (the USB-Serial-JTAG link stops in light sleep, which would break the
// remote tool), WiFi is off, the radio is not transmitting and the wait
// is at least kSleepMinMs. Wake sources: timer (the wait), SX1262 DIO1,
// touch INT and the trackball pins. The keyboard has no usable interrupt
// line (KB_INT reads low all the time on the T-Deck Plus), so keys are
// still picked up by the poll after each timed wake: up to kMaxWaitMs.
// Light sleep with PSRAM and CPU power-down has several ms of entry/exit
// overhead (esp_light_sleep_start() rejects shorter requests with
// ESP_ERR_SLEEP_TOO_SHORT_SLEEP_DURATION), so inside a sleep window the
// wait cap rises to kSleepMaxMs. The panel is off then, and a key press
// that wakes it may take that long to be seen.
constexpr uint32_t kSleepMinMs = 15;
constexpr uint32_t kSleepMaxMs = 50;
void setLightSleepWindow(bool on);

// Test-only: treat USB as disconnected for `ms` milliseconds so the
// sleep path can be exercised from the remote tool. The link drops while
// the CPU sleeps, so keep this short.
void ignoreUsbFor(uint32_t ms);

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
    uint64_t low_us;     // time with the max clock lowered to kLowMhz
    uint32_t pm_errors;  // esp_pm_configure() failures while switching
    uint32_t switches;   // clock changes
    uint32_t sleeps;     // light-sleep entries
    uint64_t slept_us;   // time spent in light sleep
    // Waits inside a sleep window that did not sleep, by reason.
    uint32_t ls_usb, ls_wifi, ls_radio, ls_pin;
    int32_t ls_last_pin;
    uint32_t wake_timer, wake_gpio, wake_other;  // light-sleep wake causes
    int32_t last_other_cause;  // esp_sleep_wakeup_cause_t of the last "other"
    uint32_t sleep_errors;     // esp_light_sleep_start() returned an error
    int32_t last_sleep_err;
    uint64_t asked_us;   // sleep time requested (compare with slept_us)  // last wake pin found away from its idle level
};

Stats stats();
void resetStats();

}  // namespace loop_pacer
