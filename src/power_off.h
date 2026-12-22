#pragma once
// Real power off (issue #335): park every peripheral, cut the peripheral
// power rail (BOARD_POWERON) and put the ESP32-S3 in deep sleep. Waking
// is a cold boot; see powerOffCheckWake() for the hold-to-wake filter.
#include <stdint.h>

// Never returns. wakeSeconds > 0 adds a timer wake (test hook); the
// trackball click (GPIO0, active low) is always a wake source.
[[noreturn]] void powerOffNow(uint32_t wakeSeconds);

// Call first thing in setup(), before BOARD_POWERON goes high. When the
// chip woke from a power off by the trackball click, require the click
// to stay held for kPowerOnHoldMs; a short press (pocket bump) sends the
// chip straight back to sleep with the rail still off.
void powerOffCheckWake();

// True when this boot is a wake from power off (timer or click).
bool powerOffWasOff();
