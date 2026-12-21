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
    pm.light_sleep_enable = false;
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
static uint32_t s_ignoreUsbUntil = 0;

void setLightSleepWindow(bool on) { s_lsWindow = on; }
void ignoreUsbFor(uint32_t ms) { s_ignoreUsbUntil = millis() + ms; }

static bool lightSleepAllowed(uint32_t ms) {
    if (!s_lsWindow || ms < kSleepMinMs) return false;
    bool usbOverride = int32_t(s_ignoreUsbUntil - millis()) > 0;
    if (!usbOverride && HWCDC::isConnected()) { s_stats.ls_usb++; return false; }
    if (WiFi.getMode() != WIFI_MODE_NULL) { s_stats.ls_wifi++; return false; }
    if (radio && radio->isTransmitting()) { s_stats.ls_radio++; return false; }
    return true;
}

struct WakePin { int pin; int idleLevel; gpio_int_type_t restore; };

// Light-sleep for up to `ms`. GPIO wakeup is level-triggered: each pin
// wakes on the level opposite its idle level (-1 = whatever it reads now).
// If a fixed-idle pin is away from its idle level, input or a radio event
// is in progress and the loop just blocks instead. gpio_wakeup_disable() clears
// the pin's interrupt type, so the edge interrupts that RadioLib and the
// trackball ISRs registered are restored afterwards.
static void lightSleep(uint32_t ms) {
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
    // Any pin away from its idle level means input or a radio event is in
    // progress: stay awake and let the next pass handle it.
    for (size_t i = 0; i < n; i++) {
        if (pins[i].idleLevel < 0) pins[i].idleLevel = digitalRead(pins[i].pin);
        if (digitalRead(pins[i].pin) != pins[i].idleLevel) {
            s_stats.ls_pin++;
            s_stats.ls_last_pin = pins[i].pin;
            ulTaskNotifyTake(pdTRUE, pdMS_TO_TICKS(ms));
            return;
        }
    }
    // A wake pin keeps a level interrupt type until restored below; with
    // its interrupt enabled (RadioLib DIO1, trackball ISRs) that level
    // would fire the ISR continuously after the wake and trip the
    // interrupt watchdog. Wakeup does not need the interrupt enabled.
    for (size_t i = 0; i < n; i++) {
        gpio_intr_disable(gpio_num_t(pins[i].pin));
        gpio_wakeup_enable(gpio_num_t(pins[i].pin),
            pins[i].idleLevel ? GPIO_INTR_LOW_LEVEL : GPIO_INTR_HIGH_LEVEL);
    }
    esp_sleep_enable_gpio_wakeup();
    esp_sleep_enable_timer_wakeup(uint64_t(ms) * 1000);
    int64_t t0 = esp_timer_get_time();
    esp_err_t err = esp_light_sleep_start();
    if (err != ESP_OK) { s_stats.sleep_errors++; s_stats.last_sleep_err = err; }
    s_stats.slept_us += uint64_t(esp_timer_get_time() - t0);
    s_stats.asked_us += uint64_t(ms) * 1000;
    s_stats.sleeps++;
    esp_sleep_wakeup_cause_t cause = esp_sleep_get_wakeup_cause();
    switch (cause) {
        case ESP_SLEEP_WAKEUP_TIMER: s_stats.wake_timer++; break;
        case ESP_SLEEP_WAKEUP_GPIO:  s_stats.wake_gpio++; break;
        default:
            s_stats.wake_other++;
            s_stats.last_other_cause = int32_t(cause);
            break;
    }
    esp_sleep_disable_wakeup_source(ESP_SLEEP_WAKEUP_TIMER);
    esp_sleep_disable_wakeup_source(ESP_SLEEP_WAKEUP_GPIO);
    for (size_t i = 0; i < n; i++) {
        gpio_wakeup_disable(gpio_num_t(pins[i].pin));
        gpio_set_intr_type(gpio_num_t(pins[i].pin), pins[i].restore);
        if (pins[i].restore != GPIO_INTR_DISABLE) gpio_intr_enable(gpio_num_t(pins[i].pin));
    }
    if (radio) radio->recheckIrqPin();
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

bool takeWork() {
    bool w = s_work;
    s_work = false;
    return w;
}

static void onSerialRx(void*, esp_event_base_t, int32_t, void*) {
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
    pm.light_sleep_enable = false;
    esp_err_t err = esp_pm_configure(&pm);
    s_pmOk = err == ESP_OK;
    if (!s_pmOk) LOG("PACER", "esp_pm_configure failed: %s", esp_err_to_name(err));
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
    if (ms > (s_lsWindow ? kSleepMaxMs : kMaxWaitMs)) {
        ms = s_lsWindow ? kSleepMaxMs : kMaxWaitMs;
    }
    // Bytes that arrived during the pass already sent a notification;
    // checking here as well covers data queued before begin().
    if (Serial.available() > 0) return;
    if (s_scaling && int32_t(millis() - s_boostUntil) >= 0) setLow(true);
    if (lightSleepAllowed(ms)) {
        lightSleep(ms);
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
