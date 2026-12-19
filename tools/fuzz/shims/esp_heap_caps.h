// Host stand-in for esp_heap_caps.h: there is no PSRAM, so every capability
// request is served from the normal heap.
#pragma once
#include <cstdlib>
#define MALLOC_CAP_SPIRAM 0
#define MALLOC_CAP_8BIT 0
inline void* heap_caps_malloc(size_t n, int) { return malloc(n); }
