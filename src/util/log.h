#pragma once

#include <Arduino.h>
#include <stdarg.h>
#include <stddef.h>

// Log prefix that remote control can filter out
// All log messages should start with this prefix followed by tag and message
// Format: #LOG#[Tag] message
// Example: #LOG#[Storage] Reading file: /test.txt

// Enable/disable logging at compile time
#ifndef LOG_ENABLED
#define LOG_ENABLED 1
#endif

// Append a formatted line to the in-memory ring buffer that backs the
// dev-server /logs endpoint. Always called with the printf-style args
// alongside Serial.printf so the on-device buffer mirrors what shows up
// on the USB console.
void log_buffer_appendf(const char* prefix, const char* fmt, ...);

// Copy the current buffer into `out` (newest entries last). Returns the
// number of bytes written; never exceeds `cap`. Lives behind a mutex so
// HTTP handlers can pull it without racing the formatter.
size_t log_buffer_snapshot(char* out, size_t cap);

// Streaming variant: copies *only* the bytes appended since the last
// call to this function (or since boot, for the first call), up to
// `cap`. Returns how many bytes were written. Used by the Lua log-
// persistence service to incrementally append to /fs/logs/system.log
// without re-writing already-flushed history. If the producer wraps
// the ring faster than the drain catches up, the gap is dropped --
// the caller sees only the latest bytes still in memory, and the
// cursor jumps forward to the oldest still-available byte.
size_t log_buffer_drain(char* out, size_t cap);

// Best-effort flush of the entire ring buffer to /fs/logs/system.log
// from C++. Designed for the panic path: the Lua flusher runs every
// FLUSH_INTERVAL_MS, leaving up to ~1 s of bytes in RAM when a
// crash hits, and this function bypasses Lua entirely to get those
// bytes onto flash before the device reboots / panics. Writes a
// "==== panic flush <reason> ms=<ms> ====\n" marker followed by
// the ring's current contents in chronological order. Returns
// nothing because the only sensible failure mode (LittleFS dead,
// disk full, mutex stuck) is to silently no-op.
//
// `reason` is a short tag like "lua_error", "shutdown", "panic" --
// kept short because every byte of the marker line eats into the
// already-tiny budget for whatever tipped the device over.
void log_panic_flush(const char* reason);

// Serialises writers of the USB serial port. The remote-control protocol
// sends binary frames over the same port that LOG() and debug prints
// use; HWCDC only locks per write() call, so a print from another task
// (e.g. the AsyncIO worker on Core 0) can land between a frame's header
// and payload and desync the host. Hold this lock for a whole frame or
// line. Recursive, so a holder may call LOG() inside the critical section.
void serial_lock();
void serial_unlock();

struct SerialLockGuard {
    SerialLockGuard() { serial_lock(); }
    ~SerialLockGuard() { serial_unlock(); }
    SerialLockGuard(const SerialLockGuard&) = delete;
    SerialLockGuard& operator=(const SerialLockGuard&) = delete;
};

#if LOG_ENABLED
    // Tee every LOG call to both Serial and the ring buffer. The
    // do/while wrapping keeps the macro safe in `if` statements.
    //
    // The log_buffer_appendf path is gated on LOG_TO_BUFFER so we
    // can flip the in-memory tee off when investigating tasks that
    // can't tolerate the per-call mutex (e.g. the OTA upload-handler
    // hot loop). Default-on so /logs continues to work for normal
    // diagnostics.
    #ifndef LOG_TO_BUFFER
    #define LOG_TO_BUFFER 1
    #endif
    #if LOG_TO_BUFFER
        #define LOG(tag, fmt, ...) do {                               \
            { SerialLockGuard _slg;                                   \
              Serial.printf("#LOG#[" tag "] " fmt "\n", ##__VA_ARGS__); } \
            log_buffer_appendf("[" tag "] ", fmt, ##__VA_ARGS__);     \
        } while (0)
        #define LOG_RAW(fmt, ...) do {                                \
            { SerialLockGuard _slg;                                   \
              Serial.printf("#LOG#" fmt "\n", ##__VA_ARGS__); }      \
            log_buffer_appendf("", fmt, ##__VA_ARGS__);               \
        } while (0)
    #else
        #define LOG(tag, fmt, ...) do {                               \
            SerialLockGuard _slg;                                     \
            Serial.printf("#LOG#[" tag "] " fmt "\n", ##__VA_ARGS__);  \
        } while (0)
        #define LOG_RAW(fmt, ...) do {                                \
            SerialLockGuard _slg;                                     \
            Serial.printf("#LOG#" fmt "\n", ##__VA_ARGS__);            \
        } while (0)
    #endif
#else
    #define LOG(tag, fmt, ...) ((void)0)
    #define LOG_RAW(fmt, ...) ((void)0)
#endif
