#include "loop_pacer.h"

#include <Arduino.h>
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "esp_sleep.h"
#include "esp_pm.h"
#include "driver/gpio.h"
#include <WiFi.h>
#include "config.h"
#include "hardware/radio.h"
#include "hardware/keyboard.h"
#include "hardware/touch.h"
#include "hardware/ble_link.h"
#include "audio/mic.h"
#include "hal/usb_serial_jtag_ll.h"
#include "util/log.h"
#include <atomic>

extern Radio* radio;
extern Keyboard* keyboard;
// audio_bindings.cpp: true while the I2S output channel is enabled (it
// holds a power-management lock that blocks light sleep).
extern bool audioOutputActive();
// system_bindings.cpp: voltage-trend estimate of "external power present".
extern bool systemIsCharging();

namespace loop_pacer {

static TaskHandle_t s_loopTask = nullptr;
static volatile bool s_enabled = true;
static Stats s_stats = {};
static bool s_scaling = true;
static bool s_low = false;
static int64_t s_lowSinceUs = 0;
static uint32_t s_boostUntil = 0;
// Background tasks that asked for the high clock (holdFast).
static std::atomic<int> s_fastHold{0};

// esp_pm_configure() succeeded at begin(); otherwise the clock stays at
// whatever the bootloader left (240 MHz) and setLow() only keeps stats.
static bool s_pmOk = false;

// With esp_pm, FreeRTOS holds a per-core CPU_FREQ_MAX lock whenever a core
// runs a non-idle task, so a fixed max of kHighMhz would run every bit of
// work at 240 MHz and drop to kLowMhz only while both cores idle. To keep
// the step-1 policy (work outside a boost runs at kLowMhz too), the max
// itself is lowered while the loop is not boosted.
static void configurePm(bool low) {
    esp_pm_config_t pm = {};
    pm.max_freq_mhz = low ? kLowMhz : kHighMhz;
    pm.min_freq_mhz = kLowMhz;
    // Auto light sleep is always allowed in the config; whether it can
    // happen is decided by s_noSleepLock (see wait()).
    pm.light_sleep_enable = true;
    esp_err_t err = esp_pm_configure(&pm);
    if (err != ESP_OK) s_stats.pm_errors++;
}

static void setLow(bool low) {
    if (low == s_low) return;
    int64_t now = esp_timer_get_time();
    if (s_low) s_stats.low_us += uint64_t(now - s_lowSinceUs);
    if (s_pmOk) configurePm(low);
    s_low = low;
    s_lowSinceUs = now;
    s_stats.switches++;
}

static volatile bool s_lsWindow = false;
static volatile uint32_t s_lsMaxMs = kSleepMaxMs;
static uint32_t s_ignoreUsbUntil = 0;
static volatile uint32_t s_usbSeenMs = 0;
// A host was really seen (SOF or received byte), as opposed to the grace
// period after boot in which s_usbSeenMs is still 0.
static volatile bool s_usbEverSeen = false;
static constexpr uint32_t kUsbHoldMs = 3000;

// NO_LIGHT_SLEEP lock. Held at all times except while the loop task is
// blocked in wait() inside an allowed window, so auto light sleep only
// happens when the wake pins are armed (and the trackball ISRs parked).
static esp_pm_lock_handle_t s_noSleepLock = nullptr;

// True while the wake pins are armed (sleepWait). The radio and touch
// interrupts stay enabled then, level-triggered, and their handlers switch
// the interrupt off after the first hit.
static volatile bool s_armed = false;

// Whether the last sleep waits really slept. Some other driver can hold a
// power-management lock (audio output, Bluetooth, an I2C transfer in
// another task); the chip then stays awake for the whole wait. The long
// wait caps only make sense while sleep works, so wait() falls back to
// the short ones after kNoSleepLimit waits without a single sleep.
static uint8_t s_noSleepWaits = 0;
static constexpr uint8_t kNoSleepLimit = 2;

// USB host link recovery.
//
// Light sleep stops the USB-Serial-JTAG peripheral. Normally that never
// happens with a host attached (see lightSleepAllowed), but when it does
// (the bench override, or a host plugged in while the device sleeps and
// misses its enumeration), the host gives up on the port: it stops
// sending SOFs and does not try again until it sees the device
// disconnect. The firmware then sees no host, keeps sleeping, and the
// port stays dead even across a restart, because a software reset does
// not release the D+ pull-up. usbReattach() pulls D+ low for
// kReattachLowMs, which the host sees as an unplug and replug, and the
// loop then stays awake for kReattachListenMs so the new enumeration
// succeeds and its SOFs are seen.
//
// A pulse is harmless without a host. It is still rationed (s_reattachLeft,
// refilled whenever a host is seen) so a device on a charger or on a
// sleeping computer's port is not toggling its pull-up forever.
static constexpr uint32_t kReattachLowMs = 100;
static constexpr uint32_t kReattachListenMs = 1500;
static constexpr uint32_t kReattachEveryMs = 120000;
static constexpr uint32_t kReattachBootMs = 4000;
static constexpr uint8_t kReattachBudget = 3;
static uint8_t s_reattachLeft = kReattachBudget;
static uint32_t s_reattachAt = 0;        // millis() of the last pulse start
static bool s_reattachLow = false;       // D+ is being held low right now
static bool s_reattachBootDone = false;
static bool s_sleptSinceUsb = false;     // slept since a host was last seen
static bool s_overrideWasOn = false;

static void usbReattachStart() {
    usb_serial_jtag_pull_override_vals_t pull = {};
    pull.dp_pu = false;
    pull.dm_pu = false;
    pull.dp_pd = true;
    pull.dm_pd = true;
    usb_serial_jtag_ll_phy_enable_pull_override(&pull);
    s_reattachLow = true;
    s_reattachAt = millis();
    if (s_reattachLeft > 0) s_reattachLeft--;
    s_stats.usb_reattach++;
}

// Called on every wait(). Ends a pulse in progress and decides whether a
// new one is due. Returns true while the loop must stay awake for it.
static bool usbReattachService(bool hostSeenRecently, bool usbOverride) {
    const uint32_t now = millis();
    if (s_reattachLow) {
        if (now - s_reattachAt < kReattachLowMs) return true;
        // Put the pull bits back to their reset values (D+ pulled up)
        // before handing control back: disabling the override alone
        // leaves the bits written for the pulse in the register, and the
        // host then never sees the device return.
        usb_serial_jtag_pull_override_vals_t idle = {};
        idle.dp_pu = true;
        idle.dm_pu = false;
        idle.dp_pd = false;
        idle.dm_pd = false;
        usb_serial_jtag_ll_phy_enable_pull_override(&idle);
        usb_serial_jtag_ll_phy_disable_pull_override();
        s_reattachLow = false;
    }
    if (hostSeenRecently) {
        s_reattachLeft = kReattachBudget;
        s_sleptSinceUsb = false;
        s_reattachBootDone = true;
        s_overrideWasOn = usbOverride;
        return false;
    }
    // Listening for the host after a pulse.
    if (s_reattachAt != 0 && now - s_reattachAt < kReattachLowMs + kReattachListenMs) {
        return true;
    }
    if (usbOverride) { s_overrideWasOn = true; return false; }
    bool due = false;
    if (s_overrideWasOn) {
        // The bench override just ended: the host was attached the whole
        // time and has very likely dropped the port.
        s_overrideWasOn = false;
        s_reattachLeft = kReattachBudget;
        due = s_sleptSinceUsb;
    } else if (!s_reattachBootDone && now >= kReattachBootMs) {
        // No host seen since boot. After a software restart a host whose
        // port gave up earlier is still waiting for a disconnect.
        s_reattachBootDone = true;
        due = true;
    } else if (s_reattachLeft > 0 && systemIsCharging()
            && (s_reattachAt == 0 || now - s_reattachAt >= kReattachEveryMs)
            && now >= kReattachBootMs) {
        // On external power with no host in sight: a charger, or a host
        // port that gave up.
        due = true;
    }
    if (!due) return false;
    usbReattachStart();
    return true;
}

void setLightSleepWindow(bool on, uint32_t maxWaitMs) {
    s_lsWindow = on;
    if (maxWaitMs < kMaxWaitMs) maxWaitMs = kMaxWaitMs;
    if (maxWaitMs > kPanelOffWaitMs) maxWaitMs = kPanelOffWaitMs;
    s_lsMaxMs = maxWaitMs;
}
void ignoreUsbFor(uint32_t ms) { s_ignoreUsbUntil = millis() + ms; }
void usbReattachNow() { usbReattachStart(); }

static bool panelOffWindow() { return s_lsWindow && s_lsMaxMs >= kPanelOffWaitMs; }

uint32_t kbScanPeriodMs() {
    if (!s_lsWindow) return kMaxWaitMs;
    return panelOffWindow() ? kKbScanPanelOffMs : kSleepMaxMs;
}

// HWCDC::isPlugged() (IDF SOF monitor) sees a host whether or not a port
// is open; isConnected() goes false when the remote tool closes the port.
// A short wake from light sleep can miss the SOFs of a host that is still
// attached, so a host counts as present for kUsbHoldMs after the last SOF
// or received byte; otherwise one sleep with a host attached (bench
// override, or a host plugged in while asleep) could keep the link down.
// The first kUsbHoldMs after boot count as "host present" as well, so
// nothing sleeps before the SOF monitor had a chance to see one.
static bool lightSleepAllowed(bool usbOverride, bool hostSeen, bool usbBusy) {
    if (!s_lsWindow || !s_noSleepLock) return false;
    if (usbBusy || (!usbOverride && hostSeen)) {
        s_stats.ls_usb++;
        return false;
    }
    if (WiFi.getMode() != WIFI_MODE_NULL) { s_stats.ls_wifi++; return false; }
    // Trackball polling mode with the panel on: the 1 ms sampler stays on
    // (see sleepWait), so a sleep could only last a fraction of a
    // millisecond. Measured: 23 000 sleep entries a second, 0 % asleep.
    // Staying awake costs less than that and keeps the sampling steady.
    if (!panelOffWindow() && keyboard
            && keyboard->getTrackballMode() == TrackballMode::POLLING) {
        s_stats.ls_tbpoll++;
        return false;
    }
    if (radio && radio->isTransmitting()) { s_stats.ls_radio++; return false; }
    return true;
}

// keepIrq: the pin's interrupt stays enabled while armed (level-triggered
// by gpio_wakeup_enable) because its handler switches it off after the
// first hit; see radioIrqFromIsr() and Touch::setLevelArmed().
struct WakePin { int pin; int idleLevel; gpio_int_type_t restore; bool keepIrq; };

// Wait up to `ms` with auto light sleep allowed. The wake pins are armed
// for GPIO wakeup first; GPIO wakeup is level-triggered, so each pin wakes
// on the level opposite its idle level (-1 = whatever it reads now). If a
// fixed-idle pin is already away from its idle level, input or a radio
// event is in progress and the loop just blocks awake. While armed, the
// pins' own interrupts are disabled: a level interrupt with RadioLib's or
// the trackball's ISR attached would fire continuously. gpio_wakeup_disable()
// clears the interrupt type, so the edge interrupts are restored afterwards.
// A GPIO wake ends the wait early (see onSleepExit), so trackball motion
// and touches are handled at once instead of at the next timed pass.
//
// The radio and touch pins keep their interrupt enabled while armed. The
// chip is not asleep for the whole wait (the keyboard scan task runs, some
// driver may hold a lock), and a pin that fires while it is awake would
// otherwise go unnoticed until the wait ends, which can now be a second
// away. Their handlers disable the level interrupt after one hit.
static void sleepWait(uint32_t ms, int64_t startUs) {
    const bool tbIrq = keyboard
        && keyboard->getTrackballMode() == TrackballMode::INTERRUPT_DRIVEN;
    const gpio_int_type_t tbRestore = tbIrq ? GPIO_INTR_NEGEDGE : GPIO_INTR_DISABLE;
    // The touch INT line is a wake source only while the controller is
    // awake: asleep (panel off) the host drives the line low itself.
    const bool touchOn = touch && touch->ready() && !touch->asleep();
    const int touchIdle = touchOn ? touch->intIdleLevel() : 0;
    WakePin pins[7] = {
        { LORA_IRQ, 0, GPIO_INTR_POSEDGE, true },
        // The trackball direction lines toggle on every step and can rest
        // at either level, so they wake on any change from their level now.
        { TRACKBALL_UP, -1, tbRestore, false },
        { TRACKBALL_DOWN, -1, tbRestore, false },
        { TRACKBALL_LEFT, -1, tbRestore, false },
        { TRACKBALL_RIGHT, -1, tbRestore, false },
        { TRACKBALL_CLICK, 1, GPIO_INTR_DISABLE, false },
        // GT911 INT: pulses away from its idle level for every sample.
        { TOUCH_INT, touchIdle,
          touchIdle ? GPIO_INTR_NEGEDGE : GPIO_INTR_POSEDGE, true },
    };
    const size_t n = touchOn ? 7 : 6;
    for (size_t i = 0; i < n; i++) {
        if (pins[i].idleLevel < 0) pins[i].idleLevel = digitalRead(pins[i].pin);
        if (digitalRead(pins[i].pin) != pins[i].idleLevel) {
            s_stats.ls_pin++;
            s_stats.ls_last_pin = pins[i].pin;
            ulTaskNotifyTake(pdTRUE, pdMS_TO_TICKS(ms));
            return;
        }
    }
    s_armed = true;
    Touch::setLevelArmed(true);
    for (size_t i = 0; i < n; i++) {
        if (!pins[i].keepIrq) gpio_intr_disable(gpio_num_t(pins[i].pin));
        gpio_wakeup_enable(gpio_num_t(pins[i].pin),
            pins[i].idleLevel ? GPIO_INTR_LOW_LEVEL : GPIO_INTR_HIGH_LEVEL);
    }
    const uint32_t sleepsBefore = s_stats.light_sleeps;
    s_stats.sleeps++;
    s_stats.asked_us += uint64_t(ms) * 1000;
    const int64_t armedUs = esp_timer_get_time();
    s_stats.section_us[kSecArm] += uint64_t(armedUs - startUs);
    // Trackball polling mode samples the pins from a 1 ms timer, which
    // ends every sleep after a millisecond. With the panel off (the long
    // wait cap) a trackball step only has to wake the screen, and the pins
    // are armed as wake sources above, so the sampler rests until the wait
    // is over. With the panel on it keeps running: polling mode is the
    // fallback for boards whose trackball needs the 1 ms sampling to feel
    // right, at the price of no light sleep.
    const bool restTbPoll = keyboard && panelOffWindow();
    if (restTbPoll) keyboard->pauseTrackballPoll();
    esp_pm_lock_release(s_noSleepLock);
    ulTaskNotifyTake(pdTRUE, pdMS_TO_TICKS(ms));
    esp_pm_lock_acquire(s_noSleepLock);
    if (restTbPoll) keyboard->resumeTrackballPoll();
    const int64_t wokeUs = esp_timer_get_time();
    for (size_t i = 0; i < n; i++) {
        gpio_wakeup_disable(gpio_num_t(pins[i].pin));
        gpio_set_intr_type(gpio_num_t(pins[i].pin), pins[i].restore);
        if (pins[i].restore != GPIO_INTR_DISABLE) gpio_intr_enable(gpio_num_t(pins[i].pin));
    }
    // Order matters. The self-disabling handlers must stay in that mode
    // until every pin is back on its edge type: a level interrupt whose
    // handler no longer switches it off would fire without end. A handler
    // that ran in between has switched its (edge) interrupt off, so the
    // kept pins are enabled once more after leaving the mode.
    s_armed = false;
    Touch::setLevelArmed(false);
    for (size_t i = 0; i < n; i++) {
        if (pins[i].keepIrq && pins[i].restore != GPIO_INTR_DISABLE) {
            gpio_intr_enable(gpio_num_t(pins[i].pin));
        }
    }
    if (radio) radio->recheckIrqPin();
    if (s_stats.light_sleeps != sleepsBefore) {
        s_noSleepWaits = 0;
        s_sleptSinceUsb = true;
    } else if (wokeUs - armedUs >= int64_t(kSleepMaxMs) * 1000
            && s_noSleepWaits < kNoSleepLimit) {
        // A wait of 20 ms or more without one sleep: something else keeps
        // the chip awake.
        s_noSleepWaits++;
    }
    s_stats.section_us[kSecArm] += uint64_t(esp_timer_get_time() - wokeUs);
}

// Auto-light-sleep exit hook, run from the idle task. Counts wake causes
// and slept time, and ends the loop's wait on a GPIO wake.
static esp_err_t onSleepExit(int64_t slept_us, void*) {
    s_stats.slept_us += uint64_t(slept_us);
    s_stats.light_sleeps++;
    uint32_t causes = esp_sleep_get_wakeup_causes();
    if (causes & BIT(ESP_SLEEP_WAKEUP_GPIO)) {
        s_stats.wake_gpio++;
        // The touch INT pulse can be over before its interrupt runs; one
        // extra poll costs less than a missed sample.
        if (touch) touch->noteIrq();
        if (s_loopTask) xTaskNotifyGive(s_loopTask);
    } else if (causes & BIT(ESP_SLEEP_WAKEUP_TIMER)) {
        s_stats.wake_timer++;
    } else {
        s_stats.wake_other++;
        s_stats.last_other_cause = int32_t(causes);
    }
    return ESP_OK;
}

void boost() {
    s_boostUntil = millis() + kBoostMs;
    setLow(false);
}

void holdFast(bool on) {
    if (on) {
        s_fastHold.fetch_add(1);
        // The clock is switched by the loop task; get it out of its wait.
        wake();
    } else {
        s_fastHold.fetch_sub(1);
    }
}

void setScaling(bool on) {
    s_scaling = on;
    if (!on) setLow(false);
}

bool scaling() { return s_scaling; }
static volatile bool s_work = false;

void noteWork() { s_work = true; }

void IRAM_ATTR wakeFromIsr() {
    s_work = true;
    if (!s_loopTask) return;
    BaseType_t woken = pdFALSE;
    vTaskNotifyGiveFromISR(s_loopTask, &woken);
    if (woken) portYIELD_FROM_ISR();
}

void IRAM_ATTR radioIrqFromIsr() {
    // Armed for wakeup, DIO1 is level-triggered and stays high until the
    // loop task reads the radio's IRQ status over SPI: one hit is enough.
    if (s_armed) gpio_intr_disable(gpio_num_t(LORA_IRQ));
    wakeFromIsr();
}

bool takeWork() {
    bool w = s_work;
    s_work = false;
    return w;
}

static void onSerialRx(void*, esp_event_base_t, int32_t, void*) {
    s_usbSeenMs = millis();
    s_usbEverSeen = true;
    wake();
}

void begin() {
    s_loopTask = xTaskGetCurrentTaskHandle();
    s_stats.since_us = esp_timer_get_time();
    // Dynamic frequency scaling (issue #309, step 2). min = 80 MHz keeps
    // APB at 80 MHz, so drivers that program peripheral dividers once
    // (LovyanGFX SPI, RadioLib over Arduino SPI, SD, LEDC, I2S, UART)
    // never see a clock change and need no APB lock of their own.
    esp_pm_config_t pm = {};
    pm.max_freq_mhz = kHighMhz;
    pm.min_freq_mhz = kLowMhz;
    pm.light_sleep_enable = true;
    esp_err_t err = esp_pm_configure(&pm);
    s_pmOk = err == ESP_OK;
    if (!s_pmOk) LOG("PACER", "esp_pm_configure failed: %s", esp_err_to_name(err));
    // Auto light sleep (step 3): blocked by this lock except inside
    // sleepWait(). GPIO wakeup is enabled once; which pins wake is set per
    // wait.
    if (esp_pm_lock_create(ESP_PM_NO_LIGHT_SLEEP, 0, "loop_awake", &s_noSleepLock) == ESP_OK) {
        esp_pm_lock_acquire(s_noSleepLock);
        esp_sleep_enable_gpio_wakeup();
        esp_pm_sleep_cbs_register_config_t cbs = {};
        cbs.exit_cb = onSleepExit;
        esp_pm_light_sleep_register_cbs(&cbs);
    } else {
        s_noSleepLock = nullptr;
    }
#if ARDUINO_USB_MODE == 1 && ARDUINO_USB_CDC_ON_BOOT == 1
    // HWCDC (USB-Serial-JTAG) posts this from the Arduino event task
    // whenever bytes arrive, so a remote-tool request ends the wait.
    Serial.onEvent(ARDUINO_HW_CDC_RX_EVENT, onSerialRx);
#endif
}

void wake() {
    if (s_loopTask) xTaskNotifyGive(s_loopTask);
}

void wait(uint32_t ms) {
    if (ms == 0 || !s_enabled || !s_loopTask) return;
    // Bytes that arrived during the pass already sent a notification;
    // checking here as well covers data queued before begin().
    if (Serial.available() > 0) return;
    if (s_fastHold.load() > 0) {
        setLow(false);
    } else if (s_scaling && int32_t(millis() - s_boostUntil) >= 0) {
        setLow(true);
    }
    const int64_t startUs = esp_timer_get_time();
    if (HWCDC::isPlugged()) {
        s_usbSeenMs = millis();
        s_usbEverSeen = true;
    }
    const bool usbOverride = int32_t(s_ignoreUsbUntil - millis()) > 0;
    const bool hostSeen = millis() - s_usbSeenMs < kUsbHoldMs;
    const bool usbBusy = usbReattachService(hostSeen && s_usbEverSeen, usbOverride);
    const bool canSleep = lightSleepAllowed(usbOverride, hostSeen, usbBusy);
    // How long one wait may last.
    //  - Outside a window: kMaxWaitMs, the poll period of everything that
    //    has no wake source of its own (WiFi remote, UDP, GPS, Bluetooth).
    //  - Inside a window while the chip really sleeps: the window's cap.
    //    Everything that needs the loop then wakes it (radio and touch
    //    interrupts, the keyboard scan task, timers, GPIO wakeup).
    //  - Inside a window without sleep (USB host, WiFi on, a driver
    //    holding a lock): the caps used before the long waits existed.
    uint32_t cap = kMaxWaitMs;
    if (s_lsWindow) {
        const bool lockHeld = ble_link::enabled() || audioOutputActive()
            || ezos::mic::is_recording() || s_noSleepWaits >= kNoSleepLimit;
        if (canSleep && !lockHeld) {
            cap = s_lsMaxMs;
        } else {
            cap = panelOffWindow() ? kAwakeIdleWaitMs : kSleepMaxMs;
            if (canSleep) s_stats.ls_lock++;
        }
    }
    if (ms > cap) ms = cap;
    if (canSleep && ms >= kSleepMinMs) {
        sleepWait(ms, startUs);
        return;
    }
    ulTaskNotifyTake(pdTRUE, pdMS_TO_TICKS(ms));
}

void recordPass(uint32_t busy_us, uint32_t waited_us, bool ranLua) {
    s_stats.passes++;
    if (ranLua) s_stats.lua_passes++;
    s_stats.busy_us += busy_us;
    s_stats.waited_us += waited_us;
    if (waited_us >= 500) s_stats.waits++;
}

void addSection(Section s, uint32_t us) { s_stats.section_us[s] += us; }

void noteSkip(Skip why) {
    if (why == Skip::Bus) s_stats.skip_bus++;
    else s_stats.skip_timer++;
}

void setEnabled(bool on) { s_enabled = on; }
bool enabled() { return s_enabled; }

Stats stats() {
    Stats st = s_stats;
    if (s_low) st.low_us += uint64_t(esp_timer_get_time() - s_lowSinceUs);
    return st;
}

void resetStats() {
    s_stats = {};
    s_stats.since_us = esp_timer_get_time();
    s_lowSinceUs = s_stats.since_us;
}

}  // namespace loop_pacer
