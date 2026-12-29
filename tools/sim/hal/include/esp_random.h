// Simulator stand-in for the ESP32 hardware RNG, backed by the host's
// random source (getrandom / crypto.getRandomValues under Emscripten).
#pragma once
#include <cstdint>
#include <cstddef>
uint32_t esp_random();
void esp_fill_random(void* buf, size_t len);
