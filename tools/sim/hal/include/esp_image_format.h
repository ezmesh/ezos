#pragma once
#include <cstdint>
#include "esp_partition.h"
typedef enum { ESP_IMAGE_VERIFY, ESP_IMAGE_VERIFY_SILENT, ESP_IMAGE_LOAD } esp_image_load_mode_t;
typedef struct { uint32_t start_addr; uint32_t image_len; } esp_image_metadata_t;
inline esp_err_t esp_image_verify(esp_image_load_mode_t, const esp_partition_pos_t* p, esp_image_metadata_t* m) {
    m->start_addr = p->offset; m->image_len = 4u << 20; return ESP_OK;
}
