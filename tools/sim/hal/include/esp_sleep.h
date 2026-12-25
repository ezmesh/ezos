#pragma once
#include <cstdint>
#include "esp_err.h"
typedef enum {
    ESP_SLEEP_WAKEUP_UNDEFINED, ESP_SLEEP_WAKEUP_ALL, ESP_SLEEP_WAKEUP_EXT0, ESP_SLEEP_WAKEUP_EXT1,
    ESP_SLEEP_WAKEUP_TIMER, ESP_SLEEP_WAKEUP_TOUCHPAD, ESP_SLEEP_WAKEUP_ULP, ESP_SLEEP_WAKEUP_GPIO,
    ESP_SLEEP_WAKEUP_UART
} esp_sleep_wakeup_cause_t;
typedef enum { ESP_EXT1_WAKEUP_ANY_LOW, ESP_EXT1_WAKEUP_ANY_HIGH } esp_sleep_ext1_wakeup_mode_t;
inline esp_sleep_wakeup_cause_t esp_sleep_get_wakeup_cause() { return ESP_SLEEP_WAKEUP_UNDEFINED; }
inline esp_err_t esp_sleep_enable_timer_wakeup(uint64_t) { return ESP_OK; }
inline esp_err_t esp_sleep_enable_ext0_wakeup(int, int) { return ESP_OK; }
inline esp_err_t esp_sleep_enable_ext1_wakeup(uint64_t, esp_sleep_ext1_wakeup_mode_t) { return ESP_OK; }
inline esp_err_t esp_sleep_enable_gpio_wakeup() { return ESP_OK; }
inline esp_err_t esp_sleep_disable_wakeup_source(int) { return ESP_OK; }
// Light sleep returns at once: the simulator's loop does its own pacing.
inline esp_err_t esp_light_sleep_start() { return ESP_OK; }
[[noreturn]] void esp_deep_sleep_start();
