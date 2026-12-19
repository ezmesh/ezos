// Host stand-in for the handful of Arduino-ESP32 symbols that the pure
// firmware sources touch. Only what the fuzz targets need is provided.
#pragma once
#include <cstdint>
#include <cstdlib>
#include <cstdio>
#include <cstdarg>
#include <cstring>
inline uint32_t millis() { return 1000000; }
inline long random(long lo, long) { return lo; }
inline void* ps_malloc(size_t n) { return malloc(n); }

// Log output is discarded so fuzzing is not slowed down by stdio.
struct HostSerial {
    void println(const char*) {}
    void print(const char*) {}
    int printf(const char*, ...) { return 0; }
};
inline HostSerial Serial;
