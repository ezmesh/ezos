#include "power_off.h"

#include <Arduino.h>
#include <LittleFS.h>
#include <SD.h>
#include <driver/gpio.h>
#include <driver/rtc_io.h>
#include <esp_sleep.h>

#include "config.h"
#include "hardware/display.h"
#include "hardware/gps.h"
#include "hardware/keyboard.h"
#include "hardware/radio.h"
#include "mesh/meshcore.h"
#include "util/log.h"

extern Display* display;
extern Keyboard* keyboard;
extern Radio* radio;
extern MeshCore* mesh;

// Survives deep sleep (RTC slow memory); garbage after a cold power-up,
// which the magic value guards against. Cleared on every boot. Marks "the last thing we did was power off".
static RTC_DATA_ATTR uint32_t s_offMagic = 0;
static constexpr uint32_t kOffMagic = 0x0FF0FF35;
static bool s_wasOff = false;

static constexpr uint32_t kPowerOnHoldMs = 700;
static constexpr gpio_num_t kWakePin = (gpio_num_t)TRACKBALL_CLICK;

static void armAndSleep(uint32_t wakeSeconds) {
    // The rail stays off through deep sleep only if GPIO10 is held low;
    // a floating pin could let the regulator enable drift up.
    gpio_hold_dis((gpio_num_t)BOARD_POWERON);
    pinMode(BOARD_POWERON, OUTPUT);
    digitalWrite(BOARD_POWERON, LOW);
    gpio_hold_en((gpio_num_t)BOARD_POWERON);
    // Backlight driver input: hold low so it can't float on.
    gpio_hold_dis((gpio_num_t)TFT_BL);
    pinMode(TFT_BL, OUTPUT);
    digitalWrite(TFT_BL, LOW);
    gpio_hold_en((gpio_num_t)TFT_BL);
    gpio_deep_sleep_hold_en();

    esp_sleep_disable_wakeup_source(ESP_SLEEP_WAKEUP_ALL);
    if (wakeSeconds > 0) {
        esp_sleep_enable_timer_wakeup((uint64_t)wakeSeconds * 1000000ULL);
    }
    // The click pin has a board pull-up, but that sits on the rail we
    // just cut; keep the RTC pull-up on so the pin reads high while off.
    rtc_gpio_init(kWakePin);
    rtc_gpio_set_direction(kWakePin, RTC_GPIO_MODE_INPUT_ONLY);
    rtc_gpio_pullup_en(kWakePin);
    rtc_gpio_pulldown_dis(kWakePin);
    esp_sleep_pd_config(ESP_PD_DOMAIN_RTC_PERIPH, ESP_PD_OPTION_ON);
    esp_sleep_enable_ext0_wakeup(kWakePin, 0);

    s_offMagic = kOffMagic;
    esp_deep_sleep_start();
    while (true) {}
}

// Pins that drive or pull up chips on the peripheral rail. Left as
// outputs (SPI CS idles high) or with pull-ups (I2C) they would feed
// current into unpowered parts through their protection diodes.
static const uint8_t kRailPins[] = {
    TFT_CS, TFT_DC, LORA_CS, LORA_RST, LORA_IRQ, LORA_BUSY,
    LORA_MOSI, LORA_MISO, LORA_SCLK, SD_CS,
    KB_I2C_SDA, KB_I2C_SCL, KB_INT, TOUCH_INT,
    I2S_BCK_PIN, I2S_WS_PIN, I2S_DATA_OUT,
    ES7210_MCLK, ES7210_SCK, ES7210_LRCK, ES7210_DIN,
    TRACKBALL_UP, TRACKBALL_DOWN, TRACKBALL_LEFT, TRACKBALL_RIGHT,
};

void powerOffNow(uint32_t wakeSeconds) {
    LOG("Power", "Power off (timer wake %lu s)", (unsigned long)wakeSeconds);

    if (mesh) mesh->flushNodes();
    if (radio) radio->sleep();
    GPS::instance().setPower(false);   // UBX backup; no-op on the L76K
    if (keyboard) keyboard->setBacklight(0);
    if (display) {
        display->setBrightness(0);
        display->setPanelSleep(true);
    }

    SD.end();
    LittleFS.end();
    Serial.flush();
    delay(50);

    for (uint8_t pin : kRailPins) {
        pinMode(pin, INPUT);   // no pull: high-Z
    }
    armAndSleep(wakeSeconds);
}

void powerOffCheckWake() {
    if (s_offMagic != kOffMagic) return;
    s_offMagic = 0;
    s_wasOff = true;
    if (esp_sleep_get_wakeup_cause() == ESP_SLEEP_WAKEUP_EXT0) {
        // Pin is still configured as RTC IO from before sleep.
        uint32_t start = millis();
        while (millis() - start < kPowerOnHoldMs) {
            if (rtc_gpio_get_level(kWakePin) != 0) {
                armAndSleep(0);   // released early: stay off
            }
            delay(10);
        }
    }
    gpio_hold_dis((gpio_num_t)BOARD_POWERON);
    gpio_hold_dis((gpio_num_t)TFT_BL);
    gpio_deep_sleep_hold_dis();
    rtc_gpio_deinit(kWakePin);
}

bool powerOffWasOff() { return s_wasOff; }
