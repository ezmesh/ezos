#include "loop_pacer.h"

#include <Arduino.h>
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"

namespace loop_pacer {

static TaskHandle_t s_loopTask = nullptr;
static volatile bool s_enabled = true;
static Stats s_stats = {};
static bool s_scaling = true;
static bool s_low = false;
static int64_t s_lowSinceUs = 0;
static uint32_t s_boostUntil = 0;

static void setLow(bool low) {
    if (low == s_low) return;
    int64_t now = esp_timer_get_time();
    if (s_low) s_stats.low_us += uint64_t(now - s_lowSinceUs);
    setCpuFrequencyMhz(low ? kLowMhz : kHighMhz);
    s_low = low;
    s_lowSinceUs = now;
    s_stats.switches++;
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
    if (ms > kMaxWaitMs) ms = kMaxWaitMs;
    // Bytes that arrived during the pass already sent a notification;
    // checking here as well covers data queued before begin().
    if (Serial.available() > 0) return;
    if (s_scaling && int32_t(millis() - s_boostUntil) >= 0) setLow(true);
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
