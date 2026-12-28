// Demo world: simulated neighbours, GPS, battery and WiFi for the
// simulator (the docs site build turns it on with --demo). Everything it
// produces is fictional and derived from a fixed seed, so two runs see the
// same nodes. The firmware is not changed: frames reach it through the
// simulated radio (sim::RadioLink), NMEA through Serial1, the battery
// through analogRead().
#pragma once
#include <cstddef>
#include <cstdint>

namespace sim {
namespace demo {

// Installs the demo radio link. Call before setup().
void enable();
bool enabled();

// Once per loop pass: advances the scripted events.
void tick();

// Page controls (web build) and tests.
void setPaused(bool paused);
bool paused();
void setSpeed(int factor);      // 1 or 5: scales the event schedule
void setBusy(bool busy);        // more traffic and a higher noise floor
void pokeDm();                  // the demo contact sends a DM now

// Hardware readings the HAL forwards here while the demo is on.
int batteryRaw();               // ADC counts on pin 4 (1650 empty .. 2150 full)
float noiseDbm();               // background RSSI for the radio monitor
int uartAvailable(int port);    // Serial1 = GPS NMEA
int uartRead(int port);

// Counters for tests: frames delivered to the device, by payload type.
uint32_t delivered(uint8_t payloadType);

}  // namespace demo
}  // namespace sim
