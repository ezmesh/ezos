// Host stand-in for the handful of Arduino-ESP32 symbols that the pure
// firmware sources touch. Shared by the fuzz targets (tools/fuzz) and the
// host binding tests (tools/tests/bindings); only what those need is
// provided.
#pragma once
#include <cstdint>
#include <cstdlib>
#include <cstdio>
#include <cstdarg>
#include <cstring>

namespace host {
// The value millis() returns. The fuzz targets leave it alone; the binding
// tests advance it to make timers fire.
inline uint32_t clockMs = 1000000;
// Receives every line the firmware prints to Serial. Null (the default)
// discards output, so fuzzing is not slowed down by stdio.
inline void (*serialSink)(const char* text) = nullptr;
}  // namespace host

inline uint32_t millis() { return host::clockMs; }
inline long random(long lo, long) { return lo; }
inline void* ps_malloc(size_t n) { return malloc(n); }

struct HostSerial {
    void println(const char* s) { if (host::serialSink) host::serialSink(s); }
    void print(const char* s) { if (host::serialSink) host::serialSink(s); }
    int printf(const char* fmt, ...) __attribute__((format(printf, 2, 3))) {
        if (!host::serialSink) return 0;
        char buf[512];
        va_list ap;
        va_start(ap, fmt);
        int n = vsnprintf(buf, sizeof(buf), fmt, ap);
        va_end(ap);
        host::serialSink(buf);
        return n;
    }
};
inline HostSerial Serial;
