#pragma once
#include <cstdint>
#include "esp_err.h"
typedef enum { ESP_MAC_WIFI_STA, ESP_MAC_WIFI_SOFTAP, ESP_MAC_BT, ESP_MAC_ETH, ESP_MAC_BASE } esp_mac_type_t;
inline esp_err_t esp_read_mac(uint8_t* mac, esp_mac_type_t) {
    static const uint8_t m[6] = {0x02, 0x5e, 0x5f, 0x00, 0x00, 0x01};  // locally administered
    for (int i = 0; i < 6; i++) mac[i] = m[i];
    return ESP_OK;
}
inline esp_err_t esp_efuse_mac_get_default(uint8_t* mac) { return esp_read_mac(mac, ESP_MAC_BASE); }
