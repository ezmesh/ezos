#pragma once
#include <cstdint>
#include <cstddef>
// Caller owns the malloc/PSRAM result and must free it.
uint8_t* decodeRle(const uint8_t* data, size_t len, size_t* outLen);
