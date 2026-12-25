#pragma once
#include "esp_err.h"
#include <cstdio>
typedef struct { int max_freq_mhz; int min_freq_mhz; bool light_sleep_enable; } esp_pm_config_t;
typedef esp_pm_config_t esp_pm_config_esp32s3_t;
typedef struct sim_pm_lock* esp_pm_lock_handle_t;
typedef enum { ESP_PM_CPU_FREQ_MAX, ESP_PM_APB_FREQ_MAX, ESP_PM_NO_LIGHT_SLEEP } esp_pm_lock_type_t;
inline esp_err_t esp_pm_configure(const void*) { return ESP_OK; }
inline esp_err_t esp_pm_get_configuration(void* c) { auto* p = (esp_pm_config_t*)c; p->max_freq_mhz = 240; p->min_freq_mhz = 240; p->light_sleep_enable = false; return ESP_OK; }
inline esp_err_t esp_pm_lock_create(esp_pm_lock_type_t, int, const char*, esp_pm_lock_handle_t* h) { *h = nullptr; return ESP_OK; }
inline esp_err_t esp_pm_lock_acquire(esp_pm_lock_handle_t) { return ESP_OK; }
inline esp_err_t esp_pm_lock_release(esp_pm_lock_handle_t) { return ESP_OK; }
inline esp_err_t esp_pm_lock_delete(esp_pm_lock_handle_t) { return ESP_OK; }
inline esp_err_t esp_pm_dump_locks(FILE* f) { fprintf(f, "(simulator: no power-management locks)\n"); return ESP_OK; }
