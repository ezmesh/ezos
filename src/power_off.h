#pragma once
// Real power off (issue #335): park every peripheral, cut the peripheral
// power rail (BOARD_POWERON) and put the ESP32-S3 in deep sleep. Waking
// is a cold boot; see powerOffCheckWake() for the hold-to-wake filter.
#include <stdint.h>

// Reason power off must wait right now (an OTA download or flash write
// is running, which a rail cut would leave half-written), or nullptr
// when it is safe to power off.
const char* powerOffBlocker();

// Quiesce background work and power off. Returns (with the refusal
// reason) only when powerOffBlocker() refuses; otherwise never returns.
// Before cutting the rail it stops audio playback and finalises an
// active recording, lets an in-flight LoRa TX finish, saves the node
// list, waits for the AsyncIO queue to drain and unmounts SD under the
// SD lock. wakeSeconds > 0 adds a timer wake (test hook); the trackball
// click (GPIO0, active low) is always a wake source.
const char* powerOffNow(uint32_t wakeSeconds);

// Call first thing in setup(), before BOARD_POWERON goes high. When the
// chip woke from a power off by the trackball click, require the click
// to stay held for kPowerOnHoldMs; a short press (pocket bump) sends the
// chip straight back to sleep with the rail still off.
void powerOffCheckWake();

// True when this boot is a wake from power off (timer or click).
bool powerOffWasOff();
