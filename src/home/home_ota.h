// Over-the-air updates for the home node. The node reads the same signed
// manifest.json the T-Deck uses (rolling-main / rolling-test release),
// verifies its Ed25519 signature against kOtaSigningPubkey
// (src/ota_pubkey.cpp), and streams home-firmware.bin into the inactive
// ota slot while the loop task keeps repeating packets.
//
// Download runs in its own FreeRTOS task on core 0. Each HTTP attempt that
// stalls (no bytes for kIdleTimeoutMs) or drops is resumed with an HTTP
// Range request; the SHA-256 runs over the whole stream and must match
// home_sha256 before the boot slot changes.
//
// Rollback: the prebuilt bootloader has CONFIG_BOOTLOADER_APP_ROLLBACK_ENABLE,
// so a freshly written image boots in PENDING_VERIFY. verifyRollbackLater()
// keeps Arduino from confirming it at once; loop() confirms it once the
// mesh is up for a minute and WiFi has reconnected (when configured), and
// rolls back if that has not happened within 10 minutes. A crash or reset
// before confirmation makes the bootloader return to the previous slot.
//
// Settings (NVS namespace "ezhome"): ota_ch = "main" | "test" (default
// test), ota_auto = "1" to check for updates every 24 hours (check only,
// never installs on its own).
#pragma once

#include <Arduino.h>

#include "status_proto.h"

namespace homeota {

enum class State : uint8_t {
    kIdle,
    kChecking,
    kUpToDate,
    kAvailable,     // a newer build is published
    kNotNewer,      // published build is older or cannot be ordered
    kDownloading,
    kRebooting,
    kError,
};

// meshOk: radio and mesh started. Used by the rollback check.
void begin(bool meshOk);
void loop();

// Start a check or an update on `channel` ("main" / "test", empty = the
// saved channel). force installs even when the build is not newer.
// Returns false with a reason when one is already running or WiFi is down.
bool startCheck(const String& channel, String& why);
bool startUpdate(const String& channel, bool force, String& why);

State state();
// True while the worker task runs (check or download): it needs core 0.
bool busy();
// Last install attempt (GET /status "ota") and its uptime in seconds
// ("ota_at", -1 = none). An update reboot reports ok or rolled_back at 0.
homestatus::OtaResult lastResult();
int32_t lastResultAt();
// esp_reset_reason() as a status_proto.h name; "ota" after an update reboot.
const char* resetReason();
const char* stateName(State s);
// Download progress 0..100, meaningful while kDownloading.
int progress();
// Version string of the last fetched manifest, or "".
String availableVersion();
String channel();

// Short key=value line for the admin channel (fits one mesh RESP).
String statusText();

// UART `update ...` command.
void uartCommand(const char* args);

// Admin `update ...` command (admin.cpp). Returns true when handled.
bool handleCommand(const String& cmd, const char* args, bool fromOwner, size_t cap,
                   uint8_t& status, uint8_t* body, size_t& bodyLen);

}  // namespace homeota
