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
// added latency) and the keyboard scan task when it queues a key; touch
// is still polled once per pass, which bounds its added latency to
// kMaxWaitMs.
namespace loop_pacer {

// Upper bound on one wait. Touch is polled once per pass, so this is
// also its worst-case added latency (the keyboard wakes the loop itself).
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

// Marks work for the next pass and ends the loop's wait. ISR-safe. Used
// by the touch INT handler.
void wakeFromIsr();

// Radio DIO1 interrupt hook (Radio::setIrqHook): wakeFromIsr(), so a
// received packet or TX-done is handled at once instead of at the next
// timed mesh poll. While the wake pins are armed for light sleep it also
// switches the (then level-triggered) DIO1 interrupt off after this hit.
void radioIrqFromIsr();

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

// Keep the CPU clock at kHighMhz while a background task computes
// (counted; every true needs one false). For work that runs outside the
// loop task and so gets no boost of its own (a TLS handshake on the
// async_io worker takes three times as long at kLowMhz). Safe from any
// task. The loop task applies it on its next pass, which holdFast()
// requests, so the first moments of the job can still run at kLowMhz:
// this is for speed, never rely on it for a deadline.
void holdFast(bool on);

// Switch clock scaling on or off (pref `cpu_idle_low`, default on). Off
// keeps the CPU at kHighMhz.
void setScaling(bool on);
bool scaling();

// Auto light sleep while idle (issue #309, step 3), pref `light_sleep`,
// default on.
//
// sdkconfig enables tickless idle and esp_pm allows light sleep, but the
// pacer holds a NO_LIGHT_SLEEP lock except while the loop task is blocked
// in wait() inside a sleep window. Lua (ezui.screen) opens the window with
// setLightSleepWindow(true, maxWaitMs) while the pref is on, GPS is off
// (its UART data would be lost while asleep) and no wakelock is held.
// wait() then also requires: USB not connected to a host (USB-Serial-JTAG
// stops in light sleep, which would break the remote tool), WiFi off, the
// radio not transmitting, and a wait of at least kSleepMinMs. Inside the
// window the chip light-sleeps whenever both cores idle and no driver
// holds a lock (the I2S channel is only enabled while audio plays).
//
// The display stays on: the backlight enable pin is a static GPIO level
// (AW9364 pulse-count dimming, hardware/backlight_light.h), which light
// sleep leaves untouched.
// Wake sources: timer (the next task deadline, at most maxWaitMs away),
// SX1262 DIO1, touch INT (while the touch controller is awake) and the
// trackball pins; a GPIO wake ends the wait at once. The keyboard has no
// usable interrupt line (KB_INT reads low all the time on the T-Deck
// Plus), so the keyboard scan task polls the matrix every kbScanPeriodMs()
// and wakes the loop when it queued a key. The loop itself therefore has
// no cadence of its own inside a window: it waits until the next Lua
// deadline or timer, capped at the window's maxWaitMs.
constexpr uint32_t kSleepMinMs = 5;
// Keyboard scan period inside a window with the panel on, and the loop's
// wait cap there while the chip cannot sleep (USB host, WiFi on).
constexpr uint32_t kSleepMaxMs = 20;
// Wait cap the UI sets with the panel on: the touch safety poll period
// (touch_bindings) is the only thing left that wants a regular pass.
constexpr uint32_t kPanelOnWaitMs = 100;
// Wait cap the UI sets with the panel off (idle stage 3). A window with
// at least this cap is treated as "nothing on screen to keep smooth".
constexpr uint32_t kPanelOffWaitMs = 1000;
// Panel off, chip unable to sleep: poll period of the loop.
constexpr uint32_t kAwakeIdleWaitMs = 100;
// Keyboard scan period with the panel off: a press only has to wake the
// screen, and a tap lasts longer than this.
constexpr uint32_t kKbScanPanelOffMs = 50;
void setLightSleepWindow(bool on, uint32_t maxWaitMs = kPanelOnWaitMs);

// Period of the keyboard scan task right now: kMaxWaitMs outside a
// light-sleep window, kSleepMaxMs inside one with the panel on,
// kKbScanPanelOffMs with it off.
uint32_t kbScanPeriodMs();

// Test-only: treat USB as disconnected for `ms` milliseconds so the
// sleep path can be exercised from the remote tool. The link drops while
// the CPU sleeps, so keep this short.
void ignoreUsbFor(uint32_t ms);

// Test hook: make the USB host see an unplug and replug now (the D+ pulse
// loop_pacer otherwise sends by itself after light sleep cost the host
// its link). The pulse runs over the next loop passes.
void usbReattachNow();

// Test-only switch (ez.bench.loop_pacing). Pacing is on by default; off
// restores the old spin-loop so before/after can be measured on one build.
void setEnabled(bool on);
bool enabled();

// Why a pass that Lua reported idle still did not wait.
enum class Skip { Bus, Timer };
void noteSkip(Skip why);

// Parts of one loop() pass, timed for ez.bench.loop_stats().sections so a
// power audit can see which part keeps the CPU awake.
enum Section : uint8_t {
    kSecRemote,   // remote control (USB + WiFi)
    kSecGps,      // GPS UART drain
    kSecTouch,    // GT911 poll
    kSecRuntime,  // LuaRuntime::update(): timers, async I/O, HTTP, bus
    kSecNet,      // UDP echo pump + BLE link pump
    kSecKeys,     // keyboard prefetch
    kSecLua,      // Lua main_loop
    // Not part of busy_us:
    kSecArm,      // wait(): sleep checks, arming and restoring the wake pins
    kSecKbScan,   // kb_scan task: matrix read over I2C + click sample
    kSectionCount
};
// Name of a section as ez.bench.loop_stats() reports it. Inline so the
// simulator, which has its own loop_pacer stubs, shares the table.
inline const char* sectionName(uint8_t s) {
    static const char* const kNames[kSectionCount] = {
        "remote", "gps", "touch", "runtime", "net", "keys", "lua",
        "arm", "kb_scan",
    };
    return s < kSectionCount ? kNames[s] : "?";
}
void addSection(Section s, uint32_t us);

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
    uint32_t sleeps;     // waits that allowed light sleep
    uint32_t light_sleeps;  // auto light sleep entries (exit hook)
    uint64_t slept_us;   // time spent in light sleep
    // Waits inside a sleep window that did not sleep, by reason.
    uint32_t ls_usb, ls_wifi, ls_radio, ls_pin, ls_tbpoll;
    uint32_t usb_reattach;  // D+ re-attach pulses sent (USB link recovery)
    uint32_t ls_lock;       // sleep waits kept short: a driver blocks sleep
    int32_t ls_last_pin;
    uint32_t wake_timer, wake_gpio, wake_other;  // light-sleep wake causes
    int32_t last_other_cause;  // esp_sleep_wakeup_cause_t of the last "other"
    uint32_t sleep_errors;     // esp_light_sleep_start() returned an error
    int32_t last_sleep_err;
    uint64_t asked_us;   // time spent in waits that allowed light sleep
    // Busy time of loop() split by section (test-only profile, see
    // Section). Up to kSecLua the sum is busy_us minus the time between sections.
    uint64_t section_us[kSectionCount];
};

Stats stats();
void resetStats();

}  // namespace loop_pacer
