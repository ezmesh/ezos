// Simulator versions of the small hardware drivers: touch panel (the
// mouse), USB mass storage, power off, the loop pacer and SNTP.
#include <Arduino.h>
#include "hardware/touch.h"
#include "hardware/usb_msc.h"
#include "power_off.h"
#include "loop_pacer.h"
#include <esp_sntp.h>
#include "sim_input.h"
#include "sim_config.h"

// ---- touch: the left mouse button is one finger ------------------------------

static bool g_touchDown = false;
static int g_touchX = 0, g_touchY = 0;
static bool g_touchChanged = false;

void sim::setTouch(bool down, int x, int y) {
    if (x < 0) x = 0;
    if (y < 0) y = 0;
    if (x >= sim::config().width) x = sim::config().width - 1;
    if (y >= sim::config().height) y = sim::config().height - 1;
    if (down != g_touchDown || x != g_touchX || y != g_touchY) g_touchChanged = true;
    g_touchDown = down;
    g_touchX = x;
    g_touchY = y;
}

bool Touch::init() {
    _ok = true;
    memcpy(_productId, "SIM", 4);
    _fwVersion = 1;
    return true;
}

// Like the GT911, report a sample only when something changed (-1 = no
// fresh sample), so a held, unmoving press is not re-reported every pass.
int Touch::read(Point* out) {
    if (!_ok || !out) return -1;
    if (!g_touchChanged) return -1;
    g_touchChanged = false;
    if (!g_touchDown) return 0;
    out[0] = Point{0, (uint16_t)g_touchX, (uint16_t)g_touchY, 30};
    return 1;
}

bool Touch::available() { return g_touchChanged; }

// The simulated controller has no sleep mode and no INT line: a changed
// mouse state stands in for the interrupt, so touch_bindings polls at once.
bool Touch::sleep() { _state = State::Asleep; return true; }
void Touch::wake() { _state = State::Awake; }
void Touch::service() {}
bool Touch::takeIrq() { return g_touchChanged; }
void Touch::noteIrq() {}
uint32_t Touch::irqCount() const { return 0; }
void Touch::setLevelArmed(bool) {}
void Touch::wakeBlocking(bool) {}
void Touch::prepareForRestart() {}

// ---- USB mass storage: not available --------------------------------------

bool SDCardUSB::_initialized = false;
bool SDCardUSB::_active = false;
bool SDCardUSB::init() { return false; }
bool SDCardUSB::start() { return false; }
void SDCardUSB::stop() {}
bool SDCardUSB::isActive() { return false; }
bool SDCardUSB::isSDAvailable() { return sim::config().sdPresent; }

// ---- power off: the simulator just exits ---------------------------------

const char* powerOffBlocker() { return nullptr; }

const char* powerOffNow(uint32_t) {
    fprintf(stderr, "[sim] power off requested: exiting\n");
    Serial.flush();
    exit(0);
}
void powerOffCheckWake() {}
bool powerOffWasOff() { return false; }

// ---- loop pacer ----------------------------------------------------------
// The device sleeps between loop passes and scales its clock. The
// simulator's main loop paces itself (sim_main.cpp); here only the work
// flag and the counters the bench bindings read are kept.

namespace loop_pacer {
static bool g_work = false;
static bool g_enabled = true;
static bool g_scaling = false;
static Stats g_stats{};
void begin() {}
void wake() { g_work = true; }
void holdFast(bool) {}
void wait(uint32_t) {}
void recordPass(uint32_t busy_us, uint32_t waited_us, bool ranLua) {
    g_stats.passes++;
    if (ranLua) g_stats.lua_passes++;
    g_stats.busy_us += busy_us;
    g_stats.waited_us += waited_us;
}
void noteWork() { g_work = true; }
void wakeFromIsr() { g_work = true; }
bool takeWork() { bool w = g_work; g_work = false; return w; }
void boost() {}
void setScaling(bool on) { g_scaling = on; }
bool scaling() { return g_scaling; }
void setLightSleepWindow(bool, uint32_t) {}
void ignoreUsbFor(uint32_t) {}
void usbReattachNow() {}
void setEnabled(bool on) { g_enabled = on; }
bool enabled() { return g_enabled; }
void noteSkip(Skip why) { if (why == Skip::Bus) g_stats.skip_bus++; else g_stats.skip_timer++; }
void addSection(Section s, uint32_t us) { g_stats.section_us[s] += us; }
Stats stats() { return g_stats; }
void resetStats() { g_stats = Stats{}; g_stats.since_us = esp_timer_get_time(); }
}  // namespace loop_pacer

// ---- SNTP: the host clock is already right ---------------------------------

static bool g_sntp = false;
bool esp_sntp_enabled() { return g_sntp; }
void esp_sntp_stop() { g_sntp = false; }
void esp_sntp_init() { g_sntp = true; }
void esp_sntp_setoperatingmode(esp_sntp_operatingmode_t) {}
