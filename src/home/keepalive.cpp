#include "keepalive.h"

#include <Preferences.h>
#include <WiFi.h>
#include <esp_wifi.h>

#include "battery.h"
#include "home_ota.h"
#include "power.h"

// Current budget (Heltec V3 at 80 MHz, WiFi associated, OLED off; figures
// from the ESP32-S3 datasheet and Heltec's measurements, not yet metered
// on this board):
//   idle, WiFi modem-sleep (DTIM)      ~25-35 mA average
//   WiFi power save off (RX always on) ~85-100 mA
//   plus a core spinning at 80 MHz     ~+10 mA
// So a burst draws roughly 95-110 mA, and pulse mode 10 s / 1500 ms adds
// about 0.15 x 70 mA ~= 10-12 mA to the average; `on` adds ~60-70 mA.
// Disabling power save is the cheapest reliable load: no extra radio
// traffic (nothing goes on air, LoRa or WiFi), only the receiver stays on.
// The spin task runs on core 0 at priority 1; the main loop, which drives
// the LoRa radio, runs on core 1 and is not touched.

namespace keepalive {
namespace {

constexpr const char* kNs = "ezhome";
constexpr const char* kKey = "keepalive";   // 9 chars, NVS limit is 15
// How often `on` re-applies the setting: a WiFi reconnect restores
// Arduino's default power save.
constexpr uint32_t kReapplyMs = 10000;

homeka::Config g_cfg;
homeka::Pulse g_pulse;
bool g_burst = false;           // pulse burst currently active
bool g_psOff = false;           // power save currently disabled by us
uint32_t g_lastApply = 0;
uint32_t g_bursts = 0;
TaskHandle_t g_spinTask = nullptr;
volatile bool g_spin = false;

void spinTask(void*) {
    for (;;) {
        ulTaskNotifyTake(pdTRUE, portMAX_DELAY);
        volatile uint32_t x = 0;
        while (g_spin) {
            // Busy work; yields every few hundred microseconds so tasks of
            // the same priority (feeds, lanlog, OTA workers) still run.
            for (int i = 0; i < 2000; i++) x = x * 1664525u + 1013904223u;
            taskYIELD();
        }
    }
}

void setPowerSave(bool on) {
    // Back on = the configured modem-sleep mode (power.h, `power wifips`).
    // esp_wifi_set_ps fails harmlessly while WiFi is not started.
    if (on) homepower::applyWifiPs();
    else if (WiFi.getMode() != WIFI_MODE_NULL) esp_wifi_set_ps(WIFI_PS_NONE);
    g_psOff = !on;
}

// Starts or stops the busy loop of a burst. It never runs while the OTA
// worker is busy: both are priority 1 on core 0, and together with a TLS
// handshake the busy loop kept the idle task from running for over 5 s,
// which trips the task watchdog and resets the node. The burst then only
// holds WiFi power save off.
void setSpin(bool on) {
    bool spin = on && !homeota::busy();
    if (spin == g_spin) return;
    g_spin = spin;
    if (spin && g_spinTask) xTaskNotifyGive(g_spinTask);
}

void setBurst(bool on) {
    if (on == g_burst) return;
    g_burst = on;
    if (on) g_bursts++;
    setPowerSave(!on);
    setSpin(on);
}

void apply(uint32_t now) {
    setBurst(false);
    if (g_cfg.mode == homeka::Mode::kOn) setPowerSave(false);
    else if (g_psOff) setPowerSave(true);
    g_pulse.reset(now);
    g_lastApply = now;
}

}  // namespace

void begin() {
    Preferences p;
    if (p.begin(kNs, true)) {
        homeka::Config c;
        if (homeka::parse(p.getString(kKey, "off").c_str(), c)) g_cfg = c;
        p.end();
    }
    xTaskCreatePinnedToCore(spinTask, "ka_spin", 2048, nullptr, 1, &g_spinTask, 0);
    apply(millis());
    Serial.printf("keepalive %s\n", statusFragment().c_str());
}

void loop() {
    uint32_t now = millis();
    if (g_cfg.mode == homeka::Mode::kPulse) {
        setBurst(g_pulse.tick(g_cfg, now));
        setSpin(g_burst);   // follows the OTA worker starting or finishing mid-burst
    } else if (g_cfg.mode == homeka::Mode::kOn && now - g_lastApply >= kReapplyMs) {
        g_lastApply = now;
        setPowerSave(false);
    }
}

const homeka::Config& config() { return g_cfg; }

bool holdingAwake() { return g_burst || g_psOff; }

String modeText() {
    char buf[24];
    homeka::format(g_cfg, buf, sizeof buf);
    return String(buf);
}

String statusFragment() {
    return "ka=" + modeText() + " pwrloss=" + String((unsigned long)battery::powerLossCount());
}

bool handleCommand(const String& args, bool owner, String& reply) {
    String a = args;
    a.trim();
    if (a.length() == 0) {
        reply = statusFragment() + " bursts=" + String((unsigned long)g_bursts) + " " +
                battery::statusFragment();
        return true;
    }
    if (!a.startsWith("keepalive")) {
        reply = "usage: power [keepalive off|on|<period_s> [<burst_ms>]]";
        return false;
    }
    String v = a.substring(9);
    v.trim();
    if (v.length() == 0) {
        reply = "ka=" + modeText();
        return true;
    }
    if (!owner) {
        reply = "owner only";
        return false;
    }
    homeka::Config c;
    if (!homeka::parse(v.c_str(), c)) {
        reply = "usage: power keepalive off|on|<period_s 2-600> [<burst_ms 100-3000, < period>]";
        return false;
    }
    char stored[24];
    homeka::formatStored(c, stored, sizeof stored);
    Preferences p;
    if (!p.begin(kNs, false) || p.putString(kKey, stored) == 0) {
        reply = "NVS failure";
        return false;
    }
    p.end();
    g_cfg = c;
    apply(millis());
    reply = statusFragment();
    return true;
}

}  // namespace keepalive
