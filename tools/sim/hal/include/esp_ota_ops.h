#pragma once
#include "esp_partition.h"
#include "esp_app_desc.h"
typedef enum { ESP_OTA_IMG_NEW, ESP_OTA_IMG_PENDING_VERIFY, ESP_OTA_IMG_VALID, ESP_OTA_IMG_INVALID, ESP_OTA_IMG_ABORTED, ESP_OTA_IMG_UNDEFINED = -1 } esp_ota_img_states_t;
typedef uint32_t esp_ota_handle_t;
inline const esp_partition_t* esp_ota_get_running_partition() { return sim_app_partition(); }
inline const esp_partition_t* esp_ota_get_boot_partition() { return sim_app_partition(); }
inline const esp_partition_t* esp_ota_get_next_update_partition(const esp_partition_t*) { return nullptr; }
inline esp_err_t esp_ota_get_partition_description(const esp_partition_t*, esp_app_desc_t* d) { *d = *esp_app_get_description(); return ESP_OK; }
inline esp_err_t esp_ota_get_state_partition(const esp_partition_t*, esp_ota_img_states_t* s) { *s = ESP_OTA_IMG_VALID; return ESP_OK; }
inline esp_err_t esp_ota_mark_app_valid_cancel_rollback() { return ESP_OK; }
inline esp_err_t esp_ota_mark_app_invalid_rollback_and_reboot() { return ESP_ERR_NOT_SUPPORTED; }
inline bool esp_ota_check_rollback_is_possible() { return false; }
