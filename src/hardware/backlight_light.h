#pragma once

// LCD backlight driver for the T-Deck / T-Deck Plus.
//
// The backlight LEDs are driven by an AW9364 constant-current driver whose
// EN pin is GPIO42. The AW9364 is not PWM-dimmable: it counts pulses. A
// rising edge after EN has been low for >2.5 ms switches it on at the
// brightest of its 16 current steps; every following low pulse of
// 0.5..500 us steps the current down by one (1/16 wraps back to 16/16);
// holding EN low for >2.5 ms switches it off. LilyGo's own examples drive
// it this way.
//
// Feeding it a 1 kHz PWM (what LovyanGFX's Light_PWM and the earlier LEDC
// version of this class did) makes every PWM period a "step down" pulse
// while the low phase stays under ~500 us, so the current cycles through
// all 16 steps at ~60 Hz: it averages out to a mid level that looks steady
// for duty >= ~50 %. Below that the low phase is longer than the chip's
// pulse window, the chip's state becomes undefined and the screen goes
// dark, flickers, or stays dark after the duty is raised again.
//
// So this driver keeps EN at a static level and sets brightness with a
// short pulse train. A static GPIO level needs no clock, so it survives
// auto light sleep unchanged and costs nothing there (the LEDC version had
// to keep RC_FAST powered during sleep).
//
// Mapping: 0 = off, 1..255 -> step 1..16 (step = ceil(b * 16 / 255)).

#include <LovyanGFX.hpp>
#include <driver/gpio.h>
#include <esp_rom_sys.h>
#include <freertos/FreeRTOS.h>

class BacklightLight : public lgfx::ILight {
public:
    static constexpr uint8_t kSteps = 16;

    void configure(int pin) { _pin = pin; }

    bool init(uint8_t brightness) override {
        gpio_num_t pin = gpio_num_t(_pin);
        gpio_reset_pin(pin);
        gpio_set_direction(pin, GPIO_MODE_OUTPUT);
        // Keep the active output configuration during light sleep, so the
        // pad is not switched to its sleep (input/floating) setting.
        gpio_sleep_sel_dis(pin);
        gpio_set_level(pin, 0);
        esp_rom_delay_us(kOffUs);  // guarantee the chip starts from "off"
        _step = 0;
        setBrightness(brightness);
        return true;
    }

    void setBrightness(uint8_t brightness) override {
        if (_pin < 0) return;
        gpio_num_t pin = gpio_num_t(_pin);
        uint8_t target = brightness == 0 ? 0 : uint8_t((brightness * kSteps + 254) / 255);
        if (target == _step) return;

        if (target == 0) {
            gpio_set_level(pin, 0);
            esp_rom_delay_us(kOffUs);  // >2.5 ms low = shutdown
            _step = 0;
            return;
        }
        if (_step == 0) {
            gpio_set_level(pin, 1);    // enable: chip starts at step 16
            esp_rom_delay_us(kEnableUs);
            _step = kSteps;
        }
        // Each low pulse steps down by one, wrapping 1 -> 16.
        uint8_t pulses = uint8_t((_step + kSteps - target) % kSteps);
        for (uint8_t i = 0; i < pulses; ++i) {
            // An interrupt inside the low phase could stretch it past the
            // 500 us pulse window, so mask interrupts for the ~2 us pulse.
            portENTER_CRITICAL(&_mux);
            gpio_set_level(pin, 0);
            esp_rom_delay_us(1);
            gpio_set_level(pin, 1);
            portEXIT_CRITICAL(&_mux);
            esp_rom_delay_us(1);
        }
        _step = target;
    }

    uint8_t step() const { return _step; }

private:
    static constexpr uint32_t kOffUs = 3000;    // datasheet: >2.5 ms
    static constexpr uint32_t kEnableUs = 50;   // LilyGo uses 30 us
    int _pin = -1;
    uint8_t _step = 0;
    portMUX_TYPE _mux = portMUX_INITIALIZER_UNLOCKED;
};
