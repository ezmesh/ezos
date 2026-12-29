// Simulator stand-in: one fake "ota_0" app partition, so firmware-info
// calls have something to report.
#pragma once
#include <cstdint>
#include <cstddef>
#include "esp_err.h"
typedef enum { ESP_PARTITION_TYPE_APP = 0, ESP_PARTITION_TYPE_DATA = 1, ESP_PARTITION_TYPE_ANY = 0xff } esp_partition_type_t;
typedef enum { ESP_PARTITION_SUBTYPE_ANY = 0xff, ESP_PARTITION_SUBTYPE_APP_OTA_0 = 0x10 } esp_partition_subtype_t;
typedef struct {
    void* flash_chip;
    esp_partition_type_t type;
    int subtype;
    uint32_t address;
    uint32_t size;
    uint32_t erase_size;
    char label[17];
    bool encrypted;
    bool readonly;
} esp_partition_t;
typedef struct { uint32_t offset; uint32_t size; } esp_partition_pos_t;
const esp_partition_t* sim_app_partition();
inline const esp_partition_t* esp_partition_find_first(esp_partition_type_t, int, const char*) { return nullptr; }
inline esp_err_t esp_partition_read(const esp_partition_t*, size_t, void*, size_t) { return ESP_ERR_NOT_SUPPORTED; }
inline esp_err_t esp_partition_write(const esp_partition_t*, size_t, const void*, size_t) { return ESP_ERR_NOT_SUPPORTED; }
inline esp_err_t esp_partition_erase_range(const esp_partition_t*, size_t, size_t) { return ESP_ERR_NOT_SUPPORTED; }
