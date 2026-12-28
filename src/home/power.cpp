#include "power.h"

#include <Preferences.h>
#include <WiFi.h>
#include <esp_wifi.h>
#include "driver/gpio.h"
#include "esp_pm.h"
#include "esp_sleep.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"

#include "../config.h"
#include "../hardware/radio.h"
#include "home_config.h"
#include "home_ota.h"
#include "battery.h"
#include "keepalive.h"
#include "lan_log.h"
#include "wifi_policy_proto.h"

// Current budget (Heltec V3, WiFi associated, OLED off; datasheet figures,
// see docs in CLAUDE.md "Home node" for what was measured on a node):
//   CPU 80 MHz, both cores idle in WAITI      ~20-25 mA
//   WiFi modem-sleep, DTIM beacons            ~2-4 mA average
//   SX1262 continuous RX, boosted gain        ~5.3 mA
//   light sleep (CPU and clocks stopped)      ~0.3-1 mA instead of the
//                                             20-25 mA idle CPU
// Light sleep therefore removes most of the idle CPU draw; how much of the
// time the chip can sleep depends on WiFi beacons and network traffic and
// is reported as slept=N% by `power stats`.

namespace homepower {
namespace {

constexpr const char* kNs = "ezhome";
constexpr const char* kSleepKey = "pm_sleep";   // 8 chars, NVS limit is 15
constexpr const char* kWifiPsKey = "wifi_ps";   // 7 chars
constexpr const char* kWifiPolKey = "wifi_pol"; // 8 chars
constexpr const char* kTzKey = "tz";
// Time zone of the `power wifi night` window until `power tz` sets one:
// central European time with daylight saving.
constexpr const char* kDefaultTz = "CET-1CEST,M3.5.0,M10.5.0/3";
// Planned WiFi-off (`power wifi`): the policy is not applied this long
// after boot, so a restart always gives a window to reach the node over
// the LAN (and time for NTP and for an OTA image to be confirmed).
constexpr uint32_t kWifiBootOnMs = 3UL * 60 * 1000;
// Shortest time between two changes, against flapping around a threshold.
constexpr uint32_t kWifiDwellMs = 60UL * 1000;
// Before WiFi goes off the hub is told (lan_log.h logWifi); the switch
// waits at least kWifiAnnounceMinMs (the admin reply to `power wifi off`
// must get out first) and at most kWifiAnnounceMaxMs for that push.
constexpr uint32_t kWifiAnnounceMinMs = 2000;
constexpr uint32_t kWifiAnnounceMaxMs = 10000;
constexpr uint32_t kWifiEvalMs = 5000;

constexpr uint32_t kCpuMhz = 80;
constexpr uint32_t kBoostMhz = 160;
// Loop wait per pass: short while awake or busy, long while light sleep
// is on and the node is idle (every wake from sleep costs about a
// millisecond of full-current run time, so fewer passes sleep deeper).
constexpr uint32_t kLoopWaitMs = 10;
constexpr uint32_t kIdleWaitMs = 100;
// Stay awake this long after UART input, so a typed session works.
constexpr uint32_t kUartHoldMs = 30000;
// ... and this long after the RX line alone woke the chip.
constexpr uint32_t kUartProbeMs = 500;
constexpr uint32_t kSampleMs = 10000;
// No light sleep this long after boot.
constexpr uint32_t kBootAwakeMs = 60000;
constexpr int kPinPrg = 0;       // PRG button, active low
constexpr int kPinUartRx = 44;   // UART0 RX (CP2102 TXD)

TaskHandle_t g_loopTask = nullptr;
Radio* g_radio = nullptr;
bool g_pmOk = false;
bool g_sleep = false;
bool g_wifiMax = false;
bool g_boost = false;
// NO_LIGHT_SLEEP lock, held at all times except inside sleepWait().
esp_pm_lock_handle_t g_awakeLock = nullptr;
// True while the wake pins are armed with level interrupts (sleepWait).
volatile bool g_armed = false;
volatile uint32_t g_uartSeenMs = 0;
volatile bool g_uartSeen = false;
volatile uint32_t g_uartRxEvents = 0;   // Serial.onReceive calls
uint32_t g_uartProbeMs = 0;
bool g_uartProbe = false;
// UART RX idles high. A line that stays low is not serial data: the
// CP2102 is unpowered (node fed through the battery connector or the 5V
// pin) and pulls it down. After kUartDeadMs of that the pin is left out
// of the wake pins until it reads high again, so such a node can sleep.
constexpr uint32_t kUartDeadMs = 2000;
uint32_t g_uartLowSince = 0;
bool g_uartLow = false;
bool g_uartDead = false;

struct Counters {
    uint32_t passes = 0;
    uint32_t sleepWaits = 0;      // waits with light sleep allowed
    uint32_t uartWakes = 0;       // wakes attributed to the UART RX line
    // Why a wait stayed awake although sleep is on.
    uint32_t blockBusy = 0, blockUart = 0, blockKeepalive = 0, blockOta = 0, blockPin = 0,
             blockWifi = 0;
};
volatile uint32_t g_lightSleeps = 0, g_wakeGpio = 0, g_wakeTimer = 0, g_wakeWifi = 0, g_wakeOther = 0;
// Microseconds asleep, 32-bit so the loop task reads it in one piece; it
// wraps after 71 minutes, which the window subtraction absorbs.
volatile uint32_t g_sleptUs = 0;
Counters g_c;

homewifi::Policy g_wifiPol;
String g_tz;
enum class WifiState : uint8_t { kOn, kAnnouncing, kOff };
WifiState g_wifiState = WifiState::kOn;
uint32_t g_wifiChangedMs = 0;     // last on/off change
uint32_t g_wifiAnnounceMs = 0;    // start of the announce phase
uint32_t g_wifiEvalMs = 0;
uint32_t g_wifiOffCount = 0;

homewifi::Inputs wifiInputs() {
    homewifi::Inputs in;
    in.battValid = battery::valid();
    in.battPct = battery::percent();
    time_t t = time(nullptr);
    if (t > 1577836800) {   // 2020-01-01: the clock has been set
        struct tm lt;
        localtime_r(&t, &lt);
        in.timeValid = true;
        in.localHour = lt.tm_hour;
        in.localMinute = lt.tm_min;
    }
    return in;
}

// Applies the `power wifi` policy. Runs from loop(); never blocks.
void wifiPolicyTick(uint32_t now) {
    if (g_wifiState == WifiState::kAnnouncing) {
        uint32_t waited = now - g_wifiAnnounceMs;
        if (waited < kWifiAnnounceMinMs) return;
        if (waited < kWifiAnnounceMaxMs && homecfg::wifiConnected() && !lanlog::idle()) return;
        // The reason may have changed while announcing (`power wifi on`).
        if (!homewifi::decide(g_wifiPol, wifiInputs(), true)) {
            g_wifiState = WifiState::kOn;
            lanlog::logWifi(false, (uint8_t)g_wifiPol.mode, 0);
            return;
        }
        homecfg::setWifiHold(homewifi::reasonName(g_wifiPol.mode));
        g_wifiState = WifiState::kOff;
        g_wifiChangedMs = now;
        g_wifiOffCount++;
        return;
    }
    if (now - g_wifiEvalMs < kWifiEvalMs) return;
    g_wifiEvalMs = now;
    bool off = g_wifiState == WifiState::kOff;
    bool want = homewifi::decide(g_wifiPol, wifiInputs(), off);
    if (want == off) return;
    if (want) {
        // Not in the boot window, not while an update is being fetched,
        // and not right after coming back on.
        homeota::State ota = homeota::state();
        if (now < kWifiBootOnMs || now - g_wifiChangedMs < kWifiDwellMs
            || ota == homeota::State::kChecking || ota == homeota::State::kDownloading
            || ota == homeota::State::kRebooting) return;
        homewifi::Inputs in = wifiInputs();
        lanlog::logWifi(true, (uint8_t)g_wifiPol.mode, homewifi::expectedOffSeconds(g_wifiPol, in));
        g_wifiState = WifiState::kAnnouncing;
        g_wifiAnnounceMs = now;
    } else {
        // `power wifi on` takes effect at once; the automatic policies
        // respect the dwell time.
        if (g_wifiPol.mode != homewifi::Mode::kOn && now - g_wifiChangedMs < kWifiDwellMs) return;
        homecfg::setWifiHold(nullptr);
        g_wifiState = WifiState::kOn;
        g_wifiChangedMs = now;
        // Queued now, delivered once WiFi has joined again.
        lanlog::logWifi(false, (uint8_t)g_wifiPol.mode, 0);
    }
}

String wifiPolText() {
    char buf[24];
    homewifi::format(g_wifiPol, buf, sizeof buf);
    return String(buf);
}

// Last finished sampling window.
struct Window {
    float busy[2] = {0, 0};
    int sleptPct = 0;
    float passesPerS = 0;
    float sleepsPerS = 0;
};
Window g_win;
uint32_t g_lastIdle[2] = {0, 0};
int64_t g_lastSampleUs = 0;
uint32_t g_lastSleptUs = 0;
uint32_t g_lastPasses = 0, g_lastSleeps = 0;
uint32_t g_lastSampleMs = 0;

void configurePm() {
    esp_pm_config_t pm = {};
    // DFS between 80 and 160 MHz only during a firmware download; the
    // idle clock stays 80 MHz so APB never changes.
    pm.max_freq_mhz = g_boost ? kBoostMhz : kCpuMhz;
    pm.min_freq_mhz = kCpuMhz;
    // Allowed in the config at all times; whether the chip may sleep is
    // decided by g_awakeLock.
    pm.light_sleep_enable = true;
    g_pmOk = esp_pm_configure(&pm) == ESP_OK;
}

// Light-sleep exit hook (runs in the idle task's context): counts wake
// causes and ends the loop's wait after a GPIO wake.
esp_err_t onSleepExit(int64_t sleptUs, void*) {
    g_sleptUs = g_sleptUs + (uint32_t)sleptUs;
    g_lightSleeps = g_lightSleeps + 1;
    uint32_t causes = esp_sleep_get_wakeup_causes();
    if (causes & BIT(ESP_SLEEP_WAKEUP_GPIO)) {
        g_wakeGpio = g_wakeGpio + 1;
        if (g_loopTask) xTaskNotifyGive(g_loopTask);
    } else if (causes & BIT(ESP_SLEEP_WAKEUP_WIFI)) {
        g_wakeWifi = g_wakeWifi + 1;     // the modem woke the chip (beacon, traffic)
    } else if (causes & BIT(ESP_SLEEP_WAKEUP_TIMER)) {
        g_wakeTimer = g_wakeTimer + 1;
    } else {
        g_wakeOther = g_wakeOther + 1;
    }
    return ESP_OK;
}

void IRAM_ATTR notifyLoopFromIsr() {
    if (!g_loopTask) return;
    BaseType_t woken = pdFALSE;
    vTaskNotifyGiveFromISR(g_loopTask, &woken);
    if (woken) portYIELD_FROM_ISR();
}

// PRG button interrupt: ends the wait so a short press is not missed by
// the 100 ms idle pass. While armed the pin's interrupt is a level
// interrupt, which would fire for as long as the button is held, so it
// switches itself off; sleepWait() restores the edge interrupt.
void IRAM_ATTR onPrgIrq() {
    if (g_armed) gpio_intr_disable((gpio_num_t)kPinPrg);
    notifyLoopFromIsr();
}

bool putPref(const char* key, const char* value) {
    Preferences p;
    if (!p.begin(kNs, false)) return false;
    bool ok = p.putString(key, value) > 0;
    p.end();
    return ok;
}

// Wait up to `ms` with automatic light sleep allowed. GPIO wakeup is
// level-triggered: DIO1 idles low and goes high on RX-done / TX-done (and
// stays high until the loop clears the IRQ), PRG and UART RX idle high.
// gpio_wakeup_enable() turns each pin's interrupt type into that level, so
// DIO1 and PRG, whose handlers stay attached, switch their own interrupt
// off on the first hit (Radio::onInterrupt -> wakeFromIsr, onPrgIrq):
// that way a packet ends the wait at once whether the chip is asleep or
// merely blocked. The edge interrupts are restored afterwards.
void sleepWait(uint32_t ms) {
    Serial.flush();   // the UART clock stops in light sleep
    const bool uartWake = !g_uartDead;
    // g_armed goes up before the first pin turns into a level interrupt
    // and comes down only after both are edge interrupts again: a level
    // interrupt whose handler does not switch it off would fire without
    // end and starve this task.
    g_armed = true;
    gpio_wakeup_enable((gpio_num_t)LORA_IRQ, GPIO_INTR_HIGH_LEVEL);
    gpio_wakeup_enable((gpio_num_t)kPinPrg, GPIO_INTR_LOW_LEVEL);
    if (uartWake) gpio_wakeup_enable((gpio_num_t)kPinUartRx, GPIO_INTR_LOW_LEVEL);
    g_c.sleepWaits++;
    uint32_t gpioBefore = g_wakeGpio;
    esp_pm_lock_release(g_awakeLock);
    ulTaskNotifyTake(pdTRUE, pdMS_TO_TICKS(ms));
    esp_pm_lock_acquire(g_awakeLock);
    bool radioHigh = digitalRead(LORA_IRQ) == HIGH;
    bool prgLow = digitalRead(kPinPrg) == LOW;
    gpio_intr_disable((gpio_num_t)LORA_IRQ);
    gpio_intr_disable((gpio_num_t)kPinPrg);
    gpio_wakeup_disable((gpio_num_t)LORA_IRQ);
    gpio_wakeup_disable((gpio_num_t)kPinPrg);
    if (uartWake) gpio_wakeup_disable((gpio_num_t)kPinUartRx);
    gpio_set_intr_type((gpio_num_t)LORA_IRQ, GPIO_INTR_POSEDGE);
    gpio_set_intr_type((gpio_num_t)kPinPrg, GPIO_INTR_NEGEDGE);
    g_armed = false;
    gpio_intr_enable((gpio_num_t)LORA_IRQ);
    gpio_intr_enable((gpio_num_t)kPinPrg);
    // An edge that fell while the interrupt was off is latched here.
    if (g_radio) g_radio->recheckIrqPin();
    // A GPIO wake with neither DIO1 nor PRG active was the UART RX line.
    // The bytes that woke the chip are lost; stay awake briefly so the
    // rest of the line is received, which then starts the long hold
    // (noteUartInput). A lone glitch on an undriven RX line (USB bridge
    // powered but without a host) costs only this short probe.
    if (uartWake && g_wakeGpio != gpioBefore && !radioHigh && !prgLow) {
        g_uartProbeMs = millis();
        g_uartProbe = true;
        g_c.uartWakes++;
    }
}

// Whether this wait may light-sleep; counts the reason when it may not.
bool sleepAllowed(bool busy) {
    if (!g_sleep || !g_pmOk || !g_awakeLock) return false;
    if (busy || (g_radio && g_radio->isTransmitting())) { g_c.blockBusy++; return false; }
    if (g_uartSeen && millis() - g_uartSeenMs < kUartHoldMs) { g_c.blockUart++; return false; }
    if (g_uartProbe && millis() - g_uartProbeMs < kUartProbeMs) { g_c.blockUart++; return false; }
    if (keepalive::holdingAwake()) { g_c.blockKeepalive++; return false; }
    // Joining WiFi (boot, AP restart) runs awake: scans and the handshake
    // are not worth sleeping through, and if sleeping ever cost the node
    // its association it stays reachable instead of sleeping on. WiFi
    // held off on purpose (`power wifi`) is no reason to stay awake.
    if (millis() < kBootAwakeMs || g_wifiState == WifiState::kAnnouncing
        || (homecfg::wifiConfigured() && !homecfg::wifiConnected() && !homecfg::wifiHeld())) {
        g_c.blockWifi++;
        return false;
    }
    homeota::State ota = homeota::state();
    if (g_boost || ota == homeota::State::kChecking || ota == homeota::State::kDownloading
        || ota == homeota::State::kRebooting) { g_c.blockOta++; return false; }
    bool uartLow = digitalRead(kPinUartRx) == LOW;
    if (!uartLow) {
        g_uartLow = g_uartDead = false;
    } else if (!g_uartLow) {
        g_uartLow = true;
        g_uartLowSince = millis();
    } else if (millis() - g_uartLowSince >= kUartDeadMs) {
        g_uartDead = true;
    }
    // A wake pin already at its active level: an event is in progress.
    if (digitalRead(LORA_IRQ) == HIGH || digitalRead(kPinPrg) == LOW
        || (uartLow && !g_uartDead)) { g_c.blockPin++; return false; }
    return true;
}

}  // namespace

void begin(Radio* radio) {
    g_radio = radio;
    g_loopTask = xTaskGetCurrentTaskHandle();
    Preferences p;
    if (p.begin(kNs, true)) {
        g_sleep = p.getString(kSleepKey, "0") == "1";
        g_wifiMax = p.getString(kWifiPsKey, "min") == "max";
        homewifi::Policy pol;
        if (homewifi::parse(p.getString(kWifiPolKey, "on").c_str(), pol)) g_wifiPol = pol;
        g_tz = p.getString(kTzKey, kDefaultTz);
        p.end();
    }
    if (g_tz.length() == 0) g_tz = kDefaultTz;
    setenv("TZ", g_tz.c_str(), 1);
    tzset();
    configurePm();
    if (!g_pmOk) {
        // esp_pm unavailable: fall back to the fixed clock, no light sleep.
        setCpuFrequencyMhz(kCpuMhz);
    } else if (esp_pm_lock_create(ESP_PM_NO_LIGHT_SLEEP, 0, "loop_awake", &g_awakeLock) == ESP_OK) {
        esp_pm_lock_acquire(g_awakeLock);
        esp_sleep_enable_gpio_wakeup();
        esp_pm_sleep_cbs_register_config_t cbs = {};
        cbs.exit_cb = onSleepExit;
        esp_pm_light_sleep_register_cbs(&cbs);
    } else {
        g_awakeLock = nullptr;
    }
    pinMode(kPinPrg, INPUT_PULLUP);
    attachInterrupt(kPinPrg, onPrgIrq, FALLING);
    g_lastSampleUs = esp_timer_get_time();
    g_lastSampleMs = millis();
    Serial.printf("power %s pm=%s\n", statusFragment().c_str(), g_pmOk ? "ok" : "fail");
}

void loop() {
    g_c.passes++;
    uint32_t now = millis();
    wifiPolicyTick(now);
    if (now - g_lastSampleMs < kSampleMs) return;
    g_lastSampleMs = now;
    int64_t nowUs = esp_timer_get_time();
    float spanUs = (float)(nowUs - g_lastSampleUs);
    if (spanUs <= 0) return;
    // Busy % per core from the FreeRTOS idle-task run time (microseconds,
    // 32-bit, wraps cleanly in the subtraction). Time in light sleep
    // counts as idle.
    for (int c = 0; c < 2; c++) {
        uint32_t idle = (uint32_t)ulTaskGetIdleRunTimeCounterForCore(c);
        float b = 100.0f * (1.0f - (float)(uint32_t)(idle - g_lastIdle[c]) / spanUs);
        g_win.busy[c] = b < 0 ? 0 : b > 100 ? 100 : b;
        g_lastIdle[c] = idle;
    }
    uint32_t slept = g_sleptUs;
    int pct = (int)(100.0f * (float)(uint32_t)(slept - g_lastSleptUs) / spanUs + 0.5f);
    g_win.sleptPct = pct < 0 ? 0 : pct > 100 ? 100 : pct;
    g_win.passesPerS = (float)(g_c.passes - g_lastPasses) * 1e6f / spanUs;
    uint32_t sleeps = g_lightSleeps;
    g_win.sleepsPerS = (float)(sleeps - g_lastSleeps) * 1e6f / spanUs;
    g_lastSleptUs = slept;
    g_lastPasses = g_c.passes;
    g_lastSleeps = sleeps;
    g_lastSampleUs = nowUs;
}

void wait(bool busy) {
    if (!g_loopTask) return;
    if (sleepAllowed(busy)) {
        sleepWait(kIdleWaitMs);
        return;
    }
    ulTaskNotifyTake(pdTRUE, pdMS_TO_TICKS(kLoopWaitMs));
}

void wake() {
    if (g_loopTask) xTaskNotifyGive(g_loopTask);
}

void IRAM_ATTR wakeFromIsr() {
    // See sleepWait(): a level interrupt must not keep firing.
    if (g_armed) gpio_intr_disable((gpio_num_t)LORA_IRQ);
    notifyLoopFromIsr();
}

void noteUartInput() {
    g_uartRxEvents = g_uartRxEvents + 1;
    g_uartSeenMs = millis();
    g_uartSeen = true;
    wake();
}

void setBoost(bool on) {
    if (on == g_boost) return;
    g_boost = on;
    if (g_pmOk) configurePm();
    else setCpuFrequencyMhz(on ? kBoostMhz : kCpuMhz);
}

void applyWifiPs() {
    // esp_wifi_set_ps fails harmlessly while WiFi is not started.
    if (WiFi.getMode() == WIFI_MODE_NULL) return;
    esp_wifi_set_ps(g_wifiMax ? WIFI_PS_MAX_MODEM : WIFI_PS_MIN_MODEM);
}

String timeZone() { return g_tz.length() > 0 ? g_tz : String(kDefaultTz); }

bool sleepEnabled() { return g_sleep; }
int sleptPercent() { return g_win.sleptPct; }

String statusFragment() {
    char buf[96];
    snprintf(buf, sizeof(buf), "cpu=%luMHz busy=%.0f/%.0f%% sleep=%s wifips=%s",
             (unsigned long)getCpuFrequencyMhz(), (double)g_win.busy[0], (double)g_win.busy[1],
             g_sleep ? "on" : "off", g_wifiMax ? "max" : "min");
    String s = buf;
    if (g_sleep) s += " slept=" + String(g_win.sleptPct) + "%";
    if (g_wifiPol.mode != homewifi::Mode::kOn) s += " wifipol=" + wifiPolText();
    return s;
}

String statsText() {
    wifi_ps_type_t ps = WIFI_PS_NONE;
    const char* psNow = "off";
    if (WiFi.getMode() != WIFI_MODE_NULL && esp_wifi_get_ps(&ps) == ESP_OK) {
        psNow = ps == WIFI_PS_NONE ? "none" : ps == WIFI_PS_MAX_MODEM ? "max" : "min";
    }
    char buf[520];
    snprintf(buf, sizeof(buf),
             "%s pm=%s psnow=%s wifirssi=%d passes=%.0f/s lsleeps=%.1f/s"
             " wake=gpio:%lu,timer:%lu,wifi:%lu,other:%lu"
             " block=busy:%lu,uart:%lu,ka:%lu,ota:%lu,pin:%lu,wifi:%lu sleepwaits=%lu uartrx=%s uart=wakes:%lu,rx:%lu",
             statusFragment().c_str(), g_pmOk ? "ok" : "fail", psNow,
             WiFi.status() == WL_CONNECTED ? (int)WiFi.RSSI() : 0,
             (double)g_win.passesPerS, (double)g_win.sleepsPerS,
             (unsigned long)g_wakeGpio, (unsigned long)g_wakeTimer, (unsigned long)g_wakeWifi,
             (unsigned long)g_wakeOther,
             (unsigned long)g_c.blockBusy, (unsigned long)g_c.blockUart,
             (unsigned long)g_c.blockKeepalive, (unsigned long)g_c.blockOta,
             (unsigned long)g_c.blockPin, (unsigned long)g_c.blockWifi,
             (unsigned long)g_c.sleepWaits,
             g_uartDead ? "low" : "ok", (unsigned long)g_c.uartWakes, (unsigned long)g_uartRxEvents);
    return String(buf);
}

bool handleCommand(const String& args, bool owner, String& reply, bool& ok) {
    String a = args;
    a.trim();
    ok = true;
    if (a == "stats") {
        reply = statsText();
        return true;
    }
    if (a == "wifi" || a.startsWith("wifi ")) {
        String v = a.substring(4);
        v.trim();
        if (v.length() == 0) {
            reply = "wifipol=" + wifiPolText() + " wifi=" + homecfg::wifiSummary() + " offs="
                    + String((unsigned long)g_wifiOffCount) + " tz=" + g_tz;
            return true;
        }
        if (!owner) {
            reply = "owner only";
            ok = false;
            return true;
        }
        homewifi::Policy pol;
        if (!homewifi::parse(v.c_str(), pol)) {
            reply = "usage: power wifi on|off|auto <pct 5-90>|night <HH-HH>";
            ok = false;
            return true;
        }
        char stored[24];
        homewifi::format(pol, stored, sizeof stored);
        if (!putPref(kWifiPolKey, stored)) {
            reply = "NVS failure";
            ok = false;
            return true;
        }
        g_wifiPol = pol;
        g_wifiEvalMs = millis() - kWifiEvalMs;   // evaluate on the next pass
        if (pol.mode == homewifi::Mode::kOn || pol.mode == homewifi::Mode::kOff) g_wifiChangedMs = millis() - kWifiDwellMs;
        reply = "wifipol=" + wifiPolText();
        if (pol.mode == homewifi::Mode::kOff) reply += " (WiFi goes off in a few seconds; mesh admin, UART or a restart reach the node)";
        return true;
    }
    if (a == "tz" || a.startsWith("tz ")) {
        String v = a.substring(2);
        v.trim();
        if (v.length() == 0) {
            reply = "tz=" + g_tz;
            return true;
        }
        if (!owner) {
            reply = "owner only";
            ok = false;
            return true;
        }
        // POSIX TZ string, e.g. CET-1CEST,M3.5.0,M10.5.0/3 or UTC0.
        bool sane = v.length() >= 3 && v.length() <= 47;
        for (size_t i = 0; sane && i < v.length(); i++) {
            char c = v[i];
            sane = c > 0x20 && c < 0x7F;
        }
        if (!sane || !putPref(kTzKey, v.c_str())) {
            reply = sane ? "NVS failure" : "usage: power tz <POSIX TZ string, e.g. CET-1CEST,M3.5.0,M10.5.0/3>";
            ok = false;
            return true;
        }
        g_tz = v;
        setenv("TZ", g_tz.c_str(), 1);
        tzset();
        reply = "tz=" + g_tz;
        return true;
    }
    bool isSleep = a == "sleep" || a.startsWith("sleep ");
    bool isPs = a == "wifips" || a.startsWith("wifips ");
    if (!isSleep && !isPs) return false;
    String v = a.substring(isSleep ? 5 : 6);
    v.trim();
    if (v.length() == 0) {
        reply = isSleep ? String("sleep=") + (g_sleep ? "on" : "off")
                        : String("wifips=") + (g_wifiMax ? "max" : "min");
        return true;
    }
    if (!owner) {
        reply = "owner only";
        ok = false;
        return true;
    }
    if (isSleep) {
        if (v != "on" && v != "off") {
            reply = "usage: power sleep on|off";
            ok = false;
            return true;
        }
        if (v == "on" && (!g_pmOk || !g_awakeLock)) {
            reply = "power management unavailable in this build";
            ok = false;
            return true;
        }
        if (!putPref(kSleepKey, v == "on" ? "1" : "0")) {
            reply = "NVS failure";
            ok = false;
            return true;
        }
        g_sleep = v == "on";
    } else {
        if (v != "min" && v != "max") {
            reply = "usage: power wifips min|max";
            ok = false;
            return true;
        }
        if (!putPref(kWifiPsKey, v.c_str())) {
            reply = "NVS failure";
            ok = false;
            return true;
        }
        g_wifiMax = v == "max";
        // Leave a keep-alive that holds power save off alone; it applies
        // the new mode itself when its burst ends.
        if (!keepalive::holdingAwake()) applyWifiPs();
    }
    reply = statusFragment();
    return true;
}

}  // namespace homepower
