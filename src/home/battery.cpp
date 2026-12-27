#include "battery.h"

#include <Preferences.h>

namespace battery {
namespace {

constexpr int kPinVbat = 1;          // ADC1_CH0
constexpr int kPinCtrl = 37;         // ADC_CTRL, switches the divider
// Heltec V3 schematic: VBAT - 390k - ADC - 100k - (ADC_CTRL switch) - GND.
constexpr uint32_t kRatioNum = 490, kRatioDen = 100;
constexpr uint32_t kReadIntervalMs = 60UL * 1000;
// The divider's source impedance (~80k) and the ADC input need time to
// settle after ADC_CTRL switches; 10 ms read ~60 mV low on one board.
constexpr uint32_t kSettleMs = 50;
constexpr int kSamples = 16;
constexpr const char* kNs = "ezhome";
constexpr const char* kKey = "batt_ctrl";   // 9 chars, NVS limit is 15

homebatt::Ctrl g_pref = homebatt::Ctrl::kAuto;
// Level that switches the divider on, once known. -1 = not found yet.
int g_active = -1;
const char* g_how = "none";
bool g_valid = false;
uint32_t g_mv = 0;
uint32_t g_adcMv = 0;
uint32_t g_lastRead = 0;
bool g_started = false;
uint32_t g_reads = 0;
homebatt::Trend g_trend;
homebatt::PowerLoss g_loss;

void dividerOff() {
    if (g_active < 0) {
        // Unknown polarity: let the board's own pull resistor hold ADC_CTRL
        // at its idle level.
        pinMode(kPinCtrl, INPUT);
        return;
    }
    pinMode(kPinCtrl, OUTPUT);
    digitalWrite(kPinCtrl, g_active ? LOW : HIGH);
}

// One averaged reading with ADC_CTRL at `level`. Returns VBAT in mV, and
// the pin voltage in adcMv. analogReadMilliVolts() goes through the
// core's esp_adc calibration (curve fitting on the S3).
uint32_t sample(int level, uint32_t& adcMv) {
    pinMode(kPinCtrl, OUTPUT);
    digitalWrite(kPinCtrl, level);
    delay(kSettleMs);
    uint32_t sum = 0, lo = UINT32_MAX, hi = 0;
    for (int i = 0; i < kSamples; i++) {
        uint32_t v = analogReadMilliVolts(kPinVbat);
        sum += v;
        if (v < lo) lo = v;
        if (v > hi) hi = v;
    }
    // Drop the extremes; WiFi bursts cause the odd outlier.
    adcMv = (sum - lo - hi) / (kSamples - 2);
    return adcMv * kRatioNum / kRatioDen;
}

void read() {
    g_reads++;
    uint32_t adc = 0, mv = 0;
    bool ok = false;
    if (g_pref != homebatt::Ctrl::kAuto) {
        int level = g_pref == homebatt::Ctrl::kHigh ? HIGH : LOW;
        mv = sample(level, adc);
        ok = homebatt::plausible(mv);
        g_active = level;
        g_how = "set";
    } else if (g_active >= 0) {
        mv = sample(g_active, adc);
        ok = homebatt::plausible(mv);
        if (!ok) g_active = -1;        // detect again next time
    }
    if (g_pref == homebatt::Ctrl::kAuto && g_active < 0) {
        // ADC_CTRL has an external pull to its idle level, so with the pin
        // released the active level is the opposite one (the approach
        // upstream MeshCore uses). Try that first, then the other level,
        // and keep whichever gives a plausible cell voltage.
        pinMode(kPinCtrl, INPUT);
        delay(2);
        int guess = digitalRead(kPinCtrl) == HIGH ? LOW : HIGH;
        mv = sample(guess, adc);
        ok = homebatt::plausible(mv);
        if (ok) {
            g_active = guess;
            g_how = "pull";
        } else {
            int other = guess == HIGH ? LOW : HIGH;
            mv = sample(other, adc);
            ok = homebatt::plausible(mv);
            if (ok) {
                g_active = other;
                g_how = "fallback";
            } else {
                g_how = "none";
            }
        }
    }
    dividerOff();
    g_adcMv = adc;
    g_valid = ok;
    if (ok) {
        g_mv = mv;
        g_trend.add(millis() / 1000, mv);
        if (g_loss.update(g_trend.state(mv)))
            Serial.printf("battery external power lost (pwrloss=%lu)\n", (unsigned long)g_loss.count());
    } else {
        g_trend.clear();
    }
}

}  // namespace

void begin() {
    analogReadResolution(12);
    // 2.5 dB covers up to ~1.25 V at the pin; 4.5 V / 4.9 is 0.92 V.
    analogSetPinAttenuation(kPinVbat, ADC_2_5db);
    Preferences p;
    if (p.begin(kNs, true)) {
        homebatt::Ctrl c;
        if (homebatt::parseCtrl(p.getString(kKey, "auto").c_str(), c)) g_pref = c;
        p.end();
    }
    read();
    g_lastRead = millis();
    g_started = true;
    Serial.printf("battery %s ctrl=%s(%s)\n", statusFragment().c_str(), homebatt::ctrlName(g_pref), g_how);
}

void loop() {
    if (!g_started) return;
    uint32_t now = millis();
    if (now - g_lastRead < kReadIntervalMs) return;
    g_lastRead = now;
    read();
}

bool valid() { return g_valid; }
uint32_t millivolts() { return g_valid ? g_mv : 0; }
int percent() { return g_valid ? homebatt::percentFromMv(g_mv) : 0; }
homebatt::Charge charge() { return g_valid ? g_trend.state(g_mv) : homebatt::Charge::kUnknown; }
bool slope(float& mvPerH) { return g_valid && g_trend.slope(mvPerH); }
uint32_t powerLossCount() { return g_loss.count(); }

String statusFragment() {
    char buf[64];
    homebatt::formatStatus(buf, sizeof(buf), g_valid, g_mv, percent(), charge());
    return String(buf);
}

String detailText() {
    char buf[200];
    float s = 0;
    bool hasSlope = slope(s);
    char slopeTxt[24];
    if (hasSlope) snprintf(slopeTxt, sizeof(slopeTxt), "%.0f", (double)s);
    else snprintf(slopeTxt, sizeof(slopeTxt), "-");
    const char* active = g_active < 0 ? "-" : g_active ? "high" : "low";
    snprintf(buf, sizeof(buf), "%s slope=%smV/h adc=%lumV ctrl=%s active=%s via=%s reads=%lu",
             statusFragment().c_str(), slopeTxt, (unsigned long)g_adcMv, homebatt::ctrlName(g_pref),
             active, g_how, (unsigned long)g_reads);
    return String(buf);
}

bool handleCommand(const String& args, bool owner, String& reply) {
    String a = args;
    a.trim();
    if (a.length() == 0) {
        reply = detailText();
        return true;
    }
    if (!a.startsWith("ctrl")) {
        reply = "usage: batt [ctrl auto|high|low]";
        return false;
    }
    String v = a.substring(4);
    v.trim();
    if (v.length() == 0) {
        reply = String("ctrl=") + homebatt::ctrlName(g_pref);
        return true;
    }
    if (!owner) {
        reply = "owner only";
        return false;
    }
    homebatt::Ctrl c;
    if (!homebatt::parseCtrl(v.c_str(), c)) {
        reply = "usage: batt ctrl auto|high|low";
        return false;
    }
    Preferences p;
    if (!p.begin(kNs, false) || p.putString(kKey, homebatt::ctrlName(c)) == 0) {
        reply = "NVS failure";
        return false;
    }
    p.end();
    g_pref = c;
    g_active = -1;
    g_trend.clear();
    read();
    g_lastRead = millis();
    reply = detailText();
    return true;
}

}  // namespace battery
