// Simulator stand-in for ESP-IDF SNTP. The simulator's clock is the host's,
// so there is nothing to sync; the client starts and never reports a sync.
#pragma once
#include <sys/time.h>
#include <cstdint>
typedef enum { SNTP_OPMODE_POLL, SNTP_OPMODE_LISTENONLY } esp_sntp_operatingmode_t;
typedef enum { SNTP_SYNC_STATUS_RESET, SNTP_SYNC_STATUS_COMPLETED, SNTP_SYNC_STATUS_IN_PROGRESS } sntp_sync_status_t;
typedef enum { SNTP_SYNC_MODE_IMMED, SNTP_SYNC_MODE_SMOOTH } sntp_sync_mode_t;
typedef void (*sntp_sync_time_cb_t)(struct timeval* tv);
bool esp_sntp_enabled();
void esp_sntp_stop();
void esp_sntp_init();
void esp_sntp_setoperatingmode(esp_sntp_operatingmode_t);
inline void sntp_setservername(uint8_t, const char*) {}
inline void esp_sntp_setservername(uint8_t, const char*) {}
inline void sntp_set_time_sync_notification_cb(sntp_sync_time_cb_t) {}
inline sntp_sync_status_t sntp_get_sync_status() { return SNTP_SYNC_STATUS_RESET; }
inline void sntp_set_sync_mode(sntp_sync_mode_t) {}
inline void sntp_set_sync_interval(uint32_t) {}
inline uint32_t sntp_get_sync_interval() { return 3600000; }
inline void sntp_restart() {}
#define sntp_enabled esp_sntp_enabled
#define sntp_stop esp_sntp_stop
#define sntp_init esp_sntp_init
#define sntp_setoperatingmode esp_sntp_setoperatingmode
