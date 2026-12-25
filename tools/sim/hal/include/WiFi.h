// Simulator stand-in for the Arduino-ESP32 WiFi object. The simulator has
// no WiFi: the station never connects, scans find nothing. ez.wifi itself
// is replaced by hal/src/stub_bindings.cpp.
#pragma once
#include <cstdint>
#include "WString.h"
typedef enum { WL_NO_SHIELD = 255, WL_IDLE_STATUS = 0, WL_NO_SSID_AVAIL, WL_SCAN_COMPLETED, WL_CONNECTED,
               WL_CONNECT_FAILED, WL_CONNECTION_LOST, WL_DISCONNECTED } wl_status_t;
typedef enum { WIFI_OFF = 0, WIFI_STA, WIFI_AP, WIFI_AP_STA } wifi_mode_t;
#define WIFI_MODE_NULL WIFI_OFF
#define WIFI_MODE_STA WIFI_STA
#define WIFI_MODE_AP WIFI_AP
#define WIFI_MODE_APSTA WIFI_AP_STA
class IPAddress {
public:
    IPAddress(uint8_t a = 0, uint8_t b = 0, uint8_t c = 0, uint8_t d = 0) : _a{a, b, c, d} {}
    String toString() const {
        char s[16];
        snprintf(s, sizeof(s), "%u.%u.%u.%u", _a[0], _a[1], _a[2], _a[3]);
        return String(s);
    }
    uint8_t operator[](int i) const { return _a[i]; }
    operator uint32_t() const { return _a[0] | _a[1] << 8 | _a[2] << 16 | (uint32_t)_a[3] << 24; }
private:
    uint8_t _a[4];
};
class WiFiClass {
public:
    wl_status_t status() { return WL_DISCONNECTED; }
    bool isConnected() { return false; }
    wifi_mode_t getMode() { return WIFI_OFF; }
    bool mode(wifi_mode_t) { return true; }
    IPAddress localIP() { return IPAddress(); }
    IPAddress softAPIP() { return IPAddress(); }
    int8_t RSSI() { return 0; }
    String SSID() { return String(); }
    String macAddress() { return String("02:5E:5F:00:00:01"); }
};
extern WiFiClass WiFi;
