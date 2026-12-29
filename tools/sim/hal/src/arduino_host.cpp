// Simulator implementation of the Arduino core and ESP-IDF system calls
// declared in hal/include: clock, delays, Serial, the ESP object, the RNG
// and the fake app partition.
#include "sim_demo.h"
#include <Arduino.h>
#include <WiFi.h>
#include <SPI.h>
#include <Wire.h>
#include <esp_partition.h>
#include <esp_app_desc.h>
#include <chrono>
#include <deque>
#include <random>
#include <thread>
#include "sim_config.h"
#include "sim_serial.h"
#include <sys/random.h>  // getrandom (Linux), getentropy (Emscripten)
#ifdef __EMSCRIPTEN__
#include <emscripten.h>
#endif

namespace sim {

Config& config() {
    static Config c;
    return c;
}

uint64_t nowUs() {
    using namespace std::chrono;
    static const auto start = steady_clock::now();
    return (uint64_t)duration_cast<microseconds>(steady_clock::now() - start).count();
}

}  // namespace sim

uint32_t millis() { return (uint32_t)(sim::nowUs() / 1000); }
uint32_t micros() { return (uint32_t)sim::nowUs(); }
int64_t esp_timer_get_time() { return (int64_t)sim::nowUs(); }

// A delay on the device lets other tasks run. Here the main loop is the
// only thread, so a delay inside a cooperative task gives way to the loop
// (see freertos_host.cpp); on the main loop natively it sleeps, and under
// Emscripten (which must never block the browser) it returns at once.
void delay(uint32_t ms) { vTaskDelay(ms); }

void delayMicroseconds(uint32_t us) {
#ifndef __EMSCRIPTEN__
    std::this_thread::sleep_for(std::chrono::microseconds(us));
#else
    (void)us;
#endif
}

void yield() {}

// ---- random ---------------------------------------------------------------

void esp_fill_random(void* buf, size_t len) {
    uint8_t* p = static_cast<uint8_t*>(buf);
#ifdef __EMSCRIPTEN__
    // getentropy() is backed by crypto.getRandomValues() and takes <= 256 bytes.
    while (len) {
        size_t n = len > 256 ? 256 : len;
        if (getentropy(p, n) != 0) abort();
        p += n;
        len -= n;
    }
#else
    while (len) {
        ssize_t n = getrandom(p, len, 0);
        if (n <= 0) abort();
        p += n;
        len -= (size_t)n;
    }
#endif
}

uint32_t esp_random() {
    uint32_t v;
    esp_fill_random(&v, sizeof(v));
    return v;
}

// Arduino's random() is a non-cryptographic PRNG; keep it seedable.
static std::minstd_rand& arduinoRng() {
    static std::minstd_rand r(1);
    return r;
}
void randomSeed(unsigned long seed) { arduinoRng().seed((unsigned)seed); }
long random(long max) { return max <= 0 ? 0 : (long)(arduinoRng()() % (unsigned long)max); }
long random(long lo, long hi) { return hi <= lo ? lo : lo + random(hi - lo); }

// ---- Serial ---------------------------------------------------------------

HostSerial Serial;
HardwareSerial Serial1(1);
int HardwareSerial::available() { return sim::demo::uartAvailable(_port); }
int HardwareSerial::read() { return sim::demo::uartRead(_port); }
int analogRead(int pin) {
    if (pin != 4) return 0;
    return sim::demo::enabled() ? sim::demo::batteryRaw() : 2150;
}
uint32_t analogReadMilliVolts(int pin) {
    // The bindings double this for the 2:1 divider.
    return pin == 4 ? uint32_t(analogRead(4) * 3300 / 4095) : 0;
}
HardwareSerial Serial2(2);

int HostSerial::available() { return (int)sim::serialRx().size(); }
int HostSerial::read() {
    auto& q = sim::serialRx();
    if (q.empty()) return -1;
    int c = q.front();
    q.pop_front();
    return c;
}
int HostSerial::peek() {
    auto& q = sim::serialRx();
    return q.empty() ? -1 : q.front();
}
size_t HostSerial::write(uint8_t c) { return write(&c, 1); }
size_t HostSerial::write(const uint8_t* buf, size_t n) {
    sim::serialTx(buf, n);
    return n;
}
void HostSerial::flush() { sim::serialFlush(); }

// ---- ESP object, restart, partitions -----------------------------------------

EspClass ESP;
uint32_t EspClass::getFreeHeap() { return 200 * 1024; }
uint32_t EspClass::getFreePsram() { return 6 * 1024 * 1024; }
void EspClass::restart() { esp_restart(); }

void esp_restart() {
    Serial.flush();
    fprintf(stderr, "[sim] esp_restart(): the simulator exits instead of rebooting\n");
    exit(0);
}

void esp_deep_sleep_start() {
    fprintf(stderr, "[sim] deep sleep requested: exiting\n");
    exit(0);
}

const esp_partition_t* sim_app_partition() {
    static esp_partition_t p = {nullptr, ESP_PARTITION_TYPE_APP, ESP_PARTITION_SUBTYPE_APP_OTA_0,
                                0x10000, 6 * 1024 * 1024, 4096, "app0", false, false};
    return &p;
}

const esp_app_desc_t* esp_app_get_description() {
    static esp_app_desc_t d = [] {
        esp_app_desc_t x{};
        snprintf(x.version, sizeof(x.version), "%s", EZOS_VERSION);
        snprintf(x.project_name, sizeof(x.project_name), "ezos-sim");
        snprintf(x.date, sizeof(x.date), "%s", __DATE__);
        snprintf(x.time, sizeof(x.time), "%s", __TIME__);
        snprintf(x.idf_ver, sizeof(x.idf_ver), "simulator");
        return x;
    }();
    return &d;
}

// ---- buses and radios that are not there -------------------------------------

WiFiClass WiFi;
SPIClass SPI;
TwoWire Wire(0);
TwoWire Wire1(1);

#ifdef __EMSCRIPTEN__
#include <cerrno>
#include <sys/time.h>
// Emscripten's libc has no settimeofday. The simulator's wall clock is
// the host's, which is already set, so GPS / NTP time syncs are refused
// the same way an unprivileged Linux process refuses them (EPERM).
extern "C" int settimeofday(const struct timeval*, const struct timezone*) {
    errno = EPERM;
    return -1;
}
#endif
