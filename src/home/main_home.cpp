// ezOS home node (issue #185): headless repeater + gateway firmware for the
// Heltec WiFi LoRa 32 V3. Reuses the C++ MeshCore stack in src/mesh/ with
// repeater mode enabled, shows a status page on the 128x64 SSD1306 OLED,
// takes configuration over the UART (home_config.h) and serves the MeshCore
// companion protocol on TCP port 5000 once WiFi is up (companion.h).
// No Lua, ezui, display driver or T-Deck peripherals are linked; the
// heltec_v3_home env selects this file via build_src_filter.

#include <Arduino.h>
#include <SPI.h>
#include <Wire.h>
#include <U8g2lib.h>
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"

#include "../hardware/radio.h"
#include "../mesh/meshcore.h"
#include "../util/ez_crypto.h"
#include "admin.h"
#include "battery.h"
#include "keepalive.h"
#include "companion.h"
#include "home_config.h"
#include "home_ota.h"
#include "lan_link.h"
#include "feeds.h"
#include "idents.h"
#include "lan_api.h"
#include "lan_log.h"
#include "mailbox.h"
#include "mesh_link.h"
#include "spam_admin.h"

namespace {

// Heltec V3 board pins (upstream MeshCore variants/heltec_v3).
constexpr int PIN_OLED_SDA = 17;
constexpr int PIN_OLED_SCL = 18;
constexpr int PIN_OLED_RST = 21;
constexpr int PIN_VEXT     = 36;   // Drive LOW to power the OLED rail

// ADVERT cadence. A FLOOD advert is re-broadcast by every repeater in
// range, so it is sent rarely, as upstream repeaters do: once ten minutes
// after boot (not at boot, so frequent restarts do not flood the mesh)
// and then every 12 hours. Neighbours learn about the node from a
// zero-hop advert (DIRECT, empty path: not repeated) shortly after boot
// and every 10 minutes after that.
constexpr uint32_t kFloodAdvertIntervalMs = 12UL * 60 * 60 * 1000;
constexpr uint32_t kFirstFloodAdvertMs = 10UL * 60 * 1000;
constexpr uint32_t kLocalAdvertIntervalMs = 10UL * 60 * 1000;
constexpr uint32_t kFirstLocalAdvertMs = 5 * 1000;
constexpr uint32_t kOledRefreshMs = 1000;
constexpr uint32_t kStatusLineMs = 10 * 1000;
// Power (issue #312): a repeater needs little compute, so the CPU runs at
// 80 MHz (APB, and with it SPI, UART and WiFi, is 80 MHz either way). The
// loop blocks for up to kLoopWaitMs per pass instead of delay(1); the
// SX1262 DIO1 interrupt and UART RX end the wait early.
constexpr uint32_t kCpuMhz = 80;
constexpr uint32_t kLoopWaitMs = 10;
constexpr int PIN_PRG = 0;   // PRG button, active low (handled in admin.cpp)

TaskHandle_t loopTask = nullptr;
bool oledOn = true;

void IRAM_ATTR onRadioIrq() {
    if (!loopTask) return;
    BaseType_t woken = pdFALSE;
    vTaskNotifyGiveFromISR(loopTask, &woken);
    if (woken) portYIELD_FROM_ISR();
}

U8G2_SSD1306_128X64_NONAME_F_HW_I2C oled(U8G2_R0, PIN_OLED_RST, PIN_OLED_SCL, PIN_OLED_SDA);

Radio radio;
MeshCore* mesh = nullptr;
bool radioOk = false;
bool firstFloodSent = false;
uint32_t lastLocalAdvert = 0;
bool firstLocalSent = false;
uint32_t lastOledRefresh = 0;
uint32_t lastStatusLine = 0;

void formatUptime(char* out, size_t len, uint32_t secs) {
    uint32_t d = secs / 86400;
    uint32_t h = (secs / 3600) % 24;
    uint32_t m = (secs / 60) % 60;
    uint32_t s = secs % 60;
    if (d > 0) {
        snprintf(out, len, "%lud %02lu:%02lu:%02lu", (unsigned long)d,
                 (unsigned long)h, (unsigned long)m, (unsigned long)s);
    } else {
        snprintf(out, len, "%02lu:%02lu:%02lu", (unsigned long)h,
                 (unsigned long)m, (unsigned long)s);
    }
}

// Node names come from NVS and may contain any byte; the u8g2 font only
// covers ASCII, so replace everything else with '?'.
void asciiSafe(char* dst, size_t len, const char* src) {
    size_t i = 0;
    for (; src[i] && i + 1 < len; i++) {
        unsigned char c = (unsigned char)src[i];
        dst[i] = (c >= 0x20 && c <= 0x7E) ? (char)c : '?';
    }
    dst[i] = '\0';
}

void drawStatus() {
    char line[32];
    oled.clearBuffer();
    oled.setFont(u8g2_font_6x10_tf);

    if (!radioOk || !mesh) {
        oled.drawStr(0, 10, "ezOS home node");
        oled.drawStr(0, 26, radioOk ? "Mesh init FAILED" : "!RF radio FAILED");
        oled.sendBuffer();
        return;
    }

    long code = homeadmin::pendingCode();
    if (code >= 0) {
        oled.drawStr(0, 10, "Pair request");
        oled.drawHLine(0, 13, 128);
        oled.setFont(u8g2_font_logisoso16_tn);
        snprintf(line, sizeof(line), "%06ld", code);
        oled.drawStr(20, 38, line);
        oled.setFont(u8g2_font_6x10_tf);
        oled.drawStr(0, 54, "Same code on device?");
        oled.drawStr(0, 64, "PRG = accept");
        oled.sendBuffer();
        return;
    }

    homeota::State ota = homeota::state();
    if (ota == homeota::State::kDownloading || ota == homeota::State::kRebooting) {
        oled.drawStr(0, 10, "Firmware update");
        oled.drawHLine(0, 13, 128);
        char ver[22];
        asciiSafe(ver, sizeof(ver), homeota::availableVersion().c_str());
        oled.drawStr(0, 26, ver);
        int pct = ota == homeota::State::kRebooting ? 100 : homeota::progress();
        oled.drawFrame(0, 34, 128, 10);
        oled.drawBox(2, 36, (124 * pct) / 100, 6);
        snprintf(line, sizeof(line), ota == homeota::State::kRebooting ? "Done, rebooting" : "%d%%  still repeating", pct);
        oled.drawStr(0, 58, line);
        oled.sendBuffer();
        return;
    }

    char name[22];
    asciiSafe(name, sizeof(name), mesh->getIdentity().getNodeName());
    oled.drawStr(0, 10, name);
    oled.drawHLine(0, 13, 128);

    if (mesh->getRxCount() > 0) {
        snprintf(line, sizeof(line), "RSSI %.0f  SNR %.1f",
                 radio.getLastRSSI(), radio.getLastSNR());
    } else {
        snprintf(line, sizeof(line), "RSSI --");
    }
    oled.drawStr(0, 24, line);

    snprintf(line, sizeof(line), "RX %lu  TX %lu",
             (unsigned long)mesh->getRxCount(), (unsigned long)mesh->getTxCount());
    oled.drawStr(0, 34, line);

    char up[20];
    formatUptime(up, sizeof(up), millis() / 1000);
    snprintf(line, sizeof(line), "N%u  Up %s", (unsigned)mesh->getNodes().size(), up);
    oled.drawStr(0, 44, line);

    snprintf(line, sizeof(line), "IP %s%s", homecfg::wifiSummary().c_str(),
             companion::clientConnected() ? " *" : "");
    oled.drawStr(0, 54, line);

    // The first seconds after boot show the firmware build instead of the
    // link line, so a glance after flashing confirms what is running.
    if (millis() < 15000) {
        snprintf(line, sizeof(line), "fw %s", homecfg::firmwareVersion());
        oled.drawStr(0, 64, line);
        oled.sendBuffer();
        return;
    }

    const char* pairTag = homeadmin::pairWindowOpen() ? " PAIR" : homeadmin::paired() ? "" : " new";
    // Battery: percent, "+" while charging, "B--" without a reading.
    char batt[12];
    if (battery::valid()) {
        homebatt::Charge ch = battery::charge();
        snprintf(batt, sizeof(batt), "B%d%%%s", battery::percent(),
                 ch == homebatt::Charge::kCharging ? "+" : ch == homebatt::Charge::kFull ? "=" : "");
    } else {
        snprintf(batt, sizeof(batt), "B--");
    }
    if (lanlink::enabled()) {
        size_t peers = lanlink::livePeers();
        snprintf(line, sizeof(line), "L%u M%u %s%s", (unsigned)peers, (unsigned)mailbox::count(), batt, pairTag);
    } else {
        snprintf(line, sizeof(line), "Link off M%u %s%s", (unsigned)mailbox::count(), batt, pairTag);
    }
    oled.drawStr(0, 64, line);

    oled.sendBuffer();
}

}  // namespace

// Turn the OLED off after the configured idle time. It stays on while a
// pairing code is pending (the code must be readable on the node) and
// while the radio or mesh failed to start (the error is the only signal).
void updateOledPower() {
    homeota::State ota = homeota::state();
    bool forceOn = !radioOk || !mesh || homeadmin::pendingCode() >= 0
        || ota == homeota::State::kDownloading || ota == homeota::State::kRebooting;
    if (forceOn || digitalRead(PIN_PRG) == LOW) homecfg::noteActivity();
    uint32_t to = homecfg::oledTimeoutS();
    bool want = forceOn || to == 0
        || millis() - homecfg::lastActivityMs() < to * 1000UL;
    if (want == oledOn) return;
    oledOn = want;
    oled.setPowerSave(want ? 0 : 1);
    if (want) drawStatus();
}

void setup() {
    Serial.begin(115200);
    delay(200);
    setCpuFrequencyMhz(kCpuMhz);
    loopTask = xTaskGetCurrentTaskHandle();
    // UART line commands end the loop wait at once.
    Serial.onReceive([]() { if (loopTask) xTaskNotifyGive(loopTask); });
    Radio::setIrqHook(onRadioIrq);
    homecfg::noteActivity();
    Serial.printf("ezOS home node (Heltec V3) %s booting\n", homecfg::firmwareVersion());
    ezcrypto::init();

    pinMode(PIN_VEXT, OUTPUT);
    digitalWrite(PIN_VEXT, LOW);
    delay(50);
    oled.begin();
    drawStatus();
    battery::begin();
    keepalive::begin();

    // The SX1262 has its own SPI bus on the Heltec V3; Radio uses the
    // default SPI instance, so route it to the LoRa pins first.
    SPI.begin(LORA_SCLK, LORA_MISO, LORA_MOSI, LORA_CS);

    // Same defaults as the T-Deck (config.h): MeshCore profile, EU868
    // 869.618 MHz, BW 62.5, SF8, CR 4/8, sync 0x12, 22 dBm.
    radioOk = radio.init();
    if (radioOk) {
        mesh = new MeshCore(radio);
        if (mesh->init()) {
            mesh->setRepeaterMode(true);
            // Periodic FLOOD adverts start after the first one (see loop()).
            mesh->setAnnounceInterval(0);
            companion::begin(mesh);
            lanlink::begin(mesh);
            homeadmin::begin(mesh);
            mailbox::begin(mesh);
            meshlink::begin(mesh);
            homespam::begin();
            feeds::begin();
            idents::begin(mesh);
            lanlog::begin(mesh);
            lanapi_srv::begin(mesh);
        } else {
            delete mesh;
            mesh = nullptr;
        }
    }
    homecfg::begin(mesh);
    homeota::begin(mesh != nullptr);
    drawStatus();
}

void loop() {
    if (mesh) {
        mesh->update();
        uint32_t now = millis();
        if (!firstLocalSent ? now >= kFirstLocalAdvertMs
                            : now - lastLocalAdvert >= kLocalAdvertIntervalMs) {
            firstLocalSent = true;
            lastLocalAdvert = now;
            mesh->sendAnnounce(false);  // zero-hop
        }
        if (!firstFloodSent && now >= kFirstFloodAdvertMs) {
            firstFloodSent = true;
            mesh->sendAnnounce(true);
            mesh->setAnnounceInterval(kFloodAdvertIntervalMs);
        }
    }

    homecfg::loop();
    homeota::loop();
    battery::loop();
    keepalive::loop();
    if (mesh) {
        companion::loop();
        lanlink::loop();
        homeadmin::loop();
        mailbox::loop();
        meshlink::loop();
        homespam::loop();
        feeds::loop();
        idents::loop();
        lanlog::loop();
        lanapi_srv::loop();
    }

    uint32_t now = millis();
    if (now - lastStatusLine >= kStatusLineMs) {
        lastStatusLine = now;
        homecfg::printStatusLine();
    }
    updateOledPower();
    if (oledOn && now - lastOledRefresh >= kOledRefreshMs) {
        lastOledRefresh = now;
        drawStatus();
    }
    ulTaskNotifyTake(pdTRUE, pdMS_TO_TICKS(kLoopWaitMs));
}
