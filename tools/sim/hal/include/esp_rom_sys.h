#pragma once
#include <cstdint>
void delayMicroseconds(uint32_t us);
inline void esp_rom_delay_us(uint32_t us) { delayMicroseconds(us); }
