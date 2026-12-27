// Pure helpers for the home node's GET /status extras (lan_api.cpp) and
// the status text lines: reset-reason names, OTA result names and the
// JSON fragment. No Arduino or ESP-IDF headers, so
// tools/tests/home_api/ can test it on the host.
//
// Fragment appended to the /status object:
//
//   ,"fw":"v1.2.3-test.4","ota":"idle","ota_at":null,"reset":"poweron",
//    "mbox":{"n":0,"away":false}
//
// ota is the result of the last install attempt: idle (none since boot
// and no update reboot), downloading, ok, failed or rolled_back. ota_at
// is the uptime in seconds when that attempt started, 0 for a result
// found at boot after an update reboot, null when ota is idle.
#pragma once

#include <cstdint>
#include <string>

namespace homestatus {

enum class OtaResult : uint8_t { kIdle, kDownloading, kOk, kFailed, kRolledBack };

const char* otaResultName(OtaResult r);

// Name for an esp_reset_reason_t value (passed as int, ESP-IDF numbering:
// 1 power-on, 3 software, 4 panic, 5..7 watchdogs, 9 brownout).
// otaRestart: the software reset was the restart after an update, as
// recorded in NVS before restarting. Returns one of ota, poweron, panic,
// brownout, wdt, sw, other.
const char* resetName(int espReason, bool otaRestart);

// Outcome of an update reboot. target: the partition label written
// before the restart ("" = no update reboot pending). running: the label
// now running. Running the target is ok; anything else means the
// bootloader or the health check went back to the old slot.
OtaResult bootOtaResult(const char* target, const char* running);

struct Extras {
    const char* fw = "";
    OtaResult ota = OtaResult::kIdle;
    int64_t otaAt = -1;  // uptime seconds, -1 = null
    const char* reset = "other";
    uint32_t mboxCount = 0;
    bool away = false;
};

// Appends the fragment above (leading comma, no braces around it). fw is
// JSON-escaped and cut to 40 bytes.
void appendExtras(std::string& out, const Extras& x);

}  // namespace homestatus
