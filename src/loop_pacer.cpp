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
#include "util/log.h"

extern Radio* radio;
extern Keyboard* keyboard;

namespace loop_pacer {

static TaskHandle_t s_loopTask = nullptr;
static volatile bool s_enabled = true;
static Stats s_stats = {};
static bool s_scaling = true;
static bool s_low = false;
static int64_t s_lowSinceUs = 0;
static uint32_t s_boostUntil = 0;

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
static constexpr uint32_t kUsbHoldMs = 3000;

// NO_LIGHT_SLEEP lock. Held at all times except while the loop task is
// blocked in wait() inside an allowed window, so auto light sleep only
// happens when the wake pins are armed (and the trackball ISRs parked).
static esp_pm_lock_handle_t s_noSleepLock = nullptr;

void setLightSleepWindow(bool on, uint32_t maxWaitMs) {
    s_lsWindow = on;
    if (maxWaitMs < kMaxWaitMs) maxWaitMs = kMaxWaitMs;
    if (maxWaitMs > 100) maxWaitMs = 100;
    s_lsMaxMs = maxWaitMs;
}
void ignoreUsbFor(uint32_t ms) { s_ignoreUsbUntil = millis() + ms; }
uint32_t maxWaitMs() { return s_lsWindow ? s_lsMaxMs : kMaxWaitMs; }

static bool lightSleepAllowed(uint32_t ms) {
    if (!s_lsWindow || !s_noSleepLock || ms < kSleepMinMs) return false;
    bool usbOverride = int32_t(s_ignoreUsbUntil - millis()) > 0;
    // HWCDC::isPlugged() (IDF SOF monitor) sees a host whether or not a
    // port is open; isConnected() goes false when the remote tool closes
    // the port. A short
    // wake from light sleep can miss the SOFs of a host that is still
    // attached, so a host counts as present for kUsbHoldMs after the last
    // SOF or received byte; otherwise one sleep with a host attached
    // (bench override, or a host plugged in while asleep) could keep the
    // link down for good.
    if (HWCDC::isPlugged()) s_usbSeenMs = millis();
    if (!usbOverride && millis() - s_usbSeenMs < kUsbHoldMs) {
        s_stats.ls_usb++;
        return false;
    }
    if (WiFi.getMode() != WIFI_MODE_NULL) { s_stats.ls_wifi++; return false; }
    // Trackball polling mode with the panel on: the 1 ms sampler stays on
    // (see sleepWait), so a sleep could only last a fraction of a
    // millisecond. Measured: 23 000 sleep entries a second, 0 % asleep.
    // Staying awake costs less than that and keeps the sampling steady.
    if (s_lsMaxMs < kPanelOffWaitMs && keyboard
            && keyboard->getTrackballMode() == TrackballMode::POLLING) {
        s_stats.ls_tbpoll++;
        return false;
    }
    if (radio && radio->isTransmitting()) { s_stats.ls_radio++; return false; }
    return true;
}

struct WakePin { int pin; int idleLevel; gpio_int_type_t restore; };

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
static void sleepWait(uint32_t ms, int64_t startUs) {
    const bool tbIrq = keyboard
        && keyboard->getTrackballMode() == TrackballMode::INTERRUPT_DRIVEN;
    const gpio_int_type_t tbRestore = tbIrq ? GPIO_INTR_NEGEDGE : GPIO_INTR_DISABLE;
    WakePin pins[] = {
        { LORA_IRQ, 0, GPIO_INTR_POSEDGE },
        { TOUCH_INT, 0, GPIO_INTR_DISABLE },   // GT911 INT idles low, pulses high
        // The trackball direction lines toggle on every step and can rest
        // at either level, so they wake on any change from their level now.
        { TRACKBALL_UP, -1, tbRestore },
        { TRACKBALL_DOWN, -1, tbRestore },
        { TRACKBALL_LEFT, -1, tbRestore },
        { TRACKBALL_RIGHT, -1, tbRestore },
        { TRACKBALL_CLICK, 1, GPIO_INTR_DISABLE },
    };
    const size_t n = sizeof(pins) / sizeof(pins[0]);
    for (size_t i = 0; i < n; i++) {
        if (pins[i].idleLevel < 0) pins[i].idleLevel = digitalRead(pins[i].pin);
        if (digitalRead(pins[i].pin) != pins[i].idleLevel) {
            s_stats.ls_pin++;
            s_stats.ls_last_pin = pins[i].pin;
            ulTaskNotifyTake(pdTRUE, pdMS_TO_TICKS(ms));
            return;
        }
    }
    for (size_t i = 0; i < n; i++) {
        gpio_intr_disable(gpio_num_t(pins[i].pin));
        gpio_wakeup_enable(gpio_num_t(pins[i].pin),
            pins[i].idleLevel ? GPIO_INTR_LOW_LEVEL : GPIO_INTR_HIGH_LEVEL);
    }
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
    const bool restTbPoll = keyboard && s_lsMaxMs >= kPanelOffWaitMs;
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
    if (radio) radio->recheckIrqPin();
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

bool takeWork() {
    bool w = s_work;
    s_work = false;
    return w;
}

static void onSerialRx(void*, esp_event_base_t, int32_t, void*) {
    s_usbSeenMs = millis();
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
    const uint32_t cap = s_lsWindow ? s_lsMaxMs : kMaxWaitMs;
    if (ms > cap) ms = cap;
    // Bytes that arrived during the pass already sent a notification;
    // checking here as well covers data queued before begin().
    if (Serial.available() > 0) return;
    if (s_scaling && int32_t(millis() - s_boostUntil) >= 0) setLow(true);
    const int64_t startUs = esp_timer_get_time();
    if (lightSleepAllowed(ms)) {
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

const char* sectionName(uint8_t s) {
    static const char* const kNames[kSectionCount] = {
        "remote", "gps", "touch", "runtime", "net", "keys", "lua",
        "arm", "kb_scan",
    };
    return s < kSectionCount ? kNames[s] : "?";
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
