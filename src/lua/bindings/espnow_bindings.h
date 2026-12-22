#pragma once

// ESP-NOW link layer shared between ez.espnow and ez.wifi.
//
// ESP-NOW rides on the WiFi radio, so ez.wifi needs to know when it is
// running: set_power(false) tears ESP-NOW down first, and the main-loop
// pump posts the receive nudge from the same place as the WiFi link
// events.

namespace espnow_link {

// True while esp_now_init() has succeeded and stop() has not run.
bool active();

// Deinitialise ESP-NOW (no-op when inactive). Leaves the radio alone.
void shutdown();

// Main-loop hook: posts `espnow/rx` once when frames are waiting and
// Lua has not drained the queue since the last post.
void pump();

}  // namespace espnow_link

// Radio helpers implemented in wifi_bindings.cpp.
// Powers the radio up in STA mode if it is off; returns true when this
// call turned it on.
bool wifiRadioEnsureOn();
// Turns the radio off again if nothing else (STA link or attempt, soft
// AP) uses it. Called when ESP-NOW stops after turning the radio on.
void wifiRadioOffIfUnused();
