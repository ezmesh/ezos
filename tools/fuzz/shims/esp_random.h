// Host stand-in for esp_random.h: a fixed-seed xorshift generator. Determinism
// keeps fuzzer crashes reproducible.
#pragma once
#include <cstddef>
#include <cstdint>
inline void esp_fill_random(void* buf, size_t len) {
    static uint64_t state = 0x9E3779B97F4A7C15ull;
    auto* p = static_cast<uint8_t*>(buf);
    for (size_t i = 0; i < len; ++i) {
        state ^= state << 13; state ^= state >> 7; state ^= state << 17;
        p[i] = static_cast<uint8_t>(state);
    }
}
