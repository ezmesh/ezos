#pragma once
// Simulator stand-in: there is no task watchdog on the host.
#include "esp_err.h"
#include "freertos/FreeRTOS.h"
inline esp_err_t esp_task_wdt_add(TaskHandle_t) { return ESP_OK; }
inline esp_err_t esp_task_wdt_delete(TaskHandle_t) { return ESP_FAIL; }
inline esp_err_t esp_task_wdt_reset() { return ESP_OK; }
