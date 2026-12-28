// Simulator stand-in for the Arduino-ESP32 core: the part of its API the
// firmware sources compiled into the simulator use. Time comes from the
// host clock, Serial goes to stdout, GPIO is a no-op. Behaviour that the
// firmware relies on (millis() wrap type, String semantics) follows the
// real core; anything hardware-specific is a harmless no-op.
#pragma once
#include <cstdint>
#include <cstdlib>
#include <cstdio>
#include <cstdarg>
#include <cstring>
#include <cmath>
#include <string>
#include <algorithm>
#include <ctime>
#include <time.h>
#include <sys/time.h>
#include "WString.h"
#include "esp_attr.h"
#include "esp_heap_caps.h"
#include "esp_random.h"
#include "esp_system.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "freertos/semphr.h"
#include "Print.h"
#include "driver/gpio.h"
#include "esp_timer.h"


#define HIGH 1
#define LOW 0
#define INPUT 0x01
#define OUTPUT 0x03
#define INPUT_PULLUP 0x05
#define INPUT_PULLDOWN 0x09
#define OUTPUT_OPEN_DRAIN 0x13
#define RISING 0x01
#define FALLING 0x02
#define CHANGE 0x03
#define PROGMEM
#define PGM_P const char*
#define F(s) (s)
#define pgm_read_byte(p) (*(const uint8_t*)(p))
#define pgm_read_word(p) (*(const uint16_t*)(p))
#define pgm_read_dword(p) (*(const uint32_t*)(p))
#define digitalPinToInterrupt(p) (p)
#ifndef PI
#define PI 3.14159265358979323846
#endif
#define DEG_TO_RAD 0.017453292519943295769236907684886
#define RAD_TO_DEG 57.295779513082320876798154814105
#define TWO_PI 6.283185307179586476925286766559
#define HALF_PI 1.5707963267948966192313216916398
#define radians(deg) ((deg) * DEG_TO_RAD)
#define degrees(rad) ((rad) * RAD_TO_DEG)
#define sq(x) ((x) * (x))
#define constrain(amt, low, high) ((amt) < (low) ? (low) : ((amt) > (high) ? (high) : (amt)))

typedef uint8_t byte;
typedef bool boolean;

uint32_t millis();
uint32_t micros();
void delay(uint32_t ms);
void delayMicroseconds(uint32_t us);
void yield();

inline void pinMode(int, int) {}
inline void digitalWrite(int, int) {}
// Inputs read low (idle, not busy, no IRQ) except GPIO0, the active-low
// BOOT button, which reads released.
inline int digitalRead(int pin) { return pin == 0 ? HIGH : LOW; }
// The only analog input the firmware reads is the battery divider on GPIO4;
// 2150 is what a full cell reads (100 % in ez.system.get_battery_percent).
// Pin 4 is the battery divider: full unless the demo world is running
// (arduino_host.cpp).
int analogRead(int pin);
uint32_t analogReadMilliVolts(int pin);
inline void analogReadResolution(int) {}
inline void analogSetAttenuation(int) {}
inline void analogWrite(int, int) {}
inline void attachInterrupt(int, void (*)(), int) {}
inline void detachInterrupt(int) {}
inline uint32_t getApbFrequency() { return 80000000; }
inline uint32_t getCpuFrequencyMhz() { return 240; }
inline bool setCpuFrequencyMhz(uint32_t) { return true; }
inline bool psramInit() { return true; }
inline bool psramFound() { return true; }
inline void* ps_malloc(size_t n) { return malloc(n); }
inline void* ps_calloc(size_t n, size_t s) { return calloc(n, s); }
inline void* ps_realloc(void* p, size_t n) { return realloc(p, n); }
inline float temperatureRead() { return 40.0f; }

long random(long max);
long random(long lo, long hi);
void randomSeed(unsigned long seed);
inline long map(long x, long in_min, long in_max, long out_min, long out_max) {
    return (x - in_min) * (out_max - out_min) / (in_max - in_min) + out_min;
}

using std::min;
using std::max;

// USB CDC / UART. Output goes to the host's stdout; input is fed by the
// simulator's remote-control bridge (sim::serialFeed), empty otherwise.
class HostSerial : public Stream {
public:
    void begin(unsigned long, int = 0, int = -1, int = -1) {}
    void end() {}
    void setRxBufferSize(size_t) {}
    void setTxBufferSize(size_t) {}
    void setTxTimeoutMs(uint32_t) {}
    void setTimeout(uint32_t) {}
    operator bool() const { return true; }
    int available() override;
    int read() override;
    int peek() override;
    size_t write(uint8_t c) override;
    size_t write(const uint8_t* buf, size_t n) override;
    using Print::write;
    void flush() override;
    int availableForWrite() { return 4096; }
};
extern HostSerial Serial;
// The T-Deck's Serial is the USB CDC (HWCDC). In the simulator a host is
// always "plugged in".
class HWCDC {
public:
    static bool isPlugged() { return true; }
    static bool isConnected() { return true; }
};
// Second UART (GPS). Receives NMEA only while the demo world runs.
class HardwareSerial : public Stream {
public:
    explicit HardwareSerial(int port = 0) : _port(port) {}
    void begin(unsigned long, uint32_t = 0, int = -1, int = -1, bool = false, unsigned long = 0) {}
    void end() {}
    void setRxBufferSize(size_t) {}
    int available() override;
    int read() override;
    int peek() override { return -1; }
    size_t write(uint8_t) override { return 1; }
    size_t write(const uint8_t*, size_t n) override { return n; }
    using Print::write;
    void flush() override {}
    int availableForWrite() { return 256; }
    operator bool() const { return true; }
    void updateBaudRate(unsigned long) {}

private:
    int _port;
};
extern HardwareSerial Serial1;
extern HardwareSerial Serial2;
#define SERIAL_8N1 0x800001c

// ESP object: chip facts, heap numbers (from the host allocator's view).
class EspClass {
public:
    uint32_t getFreeHeap();
    uint32_t getHeapSize() { return 320 * 1024; }
    uint32_t getMinFreeHeap() { return 200 * 1024; }
    uint32_t getMaxAllocHeap() { return 100 * 1024; }
    uint32_t getFreePsram();
    uint32_t getPsramSize() { return 8 * 1024 * 1024; }
    uint32_t getMaxAllocPsram() { return 4 * 1024 * 1024; }
    uint32_t getMinFreePsram() { return 6 * 1024 * 1024; }
    const char* getChipModel() { return "ezOS simulator"; }
    uint8_t getChipRevision() { return 0; }
    uint8_t getChipCores() { return 1; }
    uint32_t getCpuFreqMHz() { return 240; }
    uint32_t getFlashChipSize() { return 16 * 1024 * 1024; }
    uint32_t getFlashChipSpeed() { return 80000000; }
    uint32_t getSketchSize() { return 4 * 1024 * 1024; }
    uint32_t getFreeSketchSpace() { return 4 * 1024 * 1024; }
    String getSketchMD5() { return String("00000000000000000000000000000000"); }
    const char* getSdkVersion() { return "sim"; }
    uint64_t getEfuseMac() { return 0x0000a1b2c3d4e5f6ULL; }
    uint32_t getCycleCount() { return micros() * 240; }
    [[noreturn]] void restart();
};
extern EspClass ESP;
