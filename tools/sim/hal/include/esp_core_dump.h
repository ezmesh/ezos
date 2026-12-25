#pragma once
#include <cstddef>
#include <cstdint>
#include "esp_err.h"
inline esp_err_t esp_core_dump_image_check() { return ESP_ERR_NOT_FOUND; }
inline esp_err_t esp_core_dump_image_get(size_t* addr, size_t* size) { *addr = 0; *size = 0; return ESP_ERR_NOT_FOUND; }
inline esp_err_t esp_core_dump_image_erase() { return ESP_OK; }
typedef struct { uint32_t exc_task_dummy; } esp_core_dump_summary_t;
inline esp_err_t esp_core_dump_get_summary(esp_core_dump_summary_t*) { return ESP_ERR_NOT_FOUND; }
