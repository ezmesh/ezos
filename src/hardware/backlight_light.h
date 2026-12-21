#pragma once

// LCD backlight PWM that keeps running in light sleep (issue #309, step 3).
//
// LovyanGFX's Light_PWM goes through Arduino's ledcAttach(), which clocks
// LEDC from APB. APB stops in light sleep, so with auto light sleep and the
// screen on the backlight would flicker at the sleep cadence. This driver
// clocks the LEDC timer from RC_FAST (~17.5 MHz, stays on in light sleep)
// and marks the channel LEDC_SLEEP_MODE_KEEP_ALIVE, which makes ESP-IDF keep
// the RC_FAST clock and the LEDC output powered while asleep. Duty mapping
// matches Light_PWM (9 bits, 255 = always on).

#include <LovyanGFX.hpp>
#include <driver/ledc.h>
#include <driver/gpio.h>

class BacklightLight : public lgfx::ILight {
public:
    void configure(int pin, uint32_t freqHz, ledc_channel_t channel, ledc_timer_t timer) {
        _pin = pin;
        _freq = freqHz;
        _channel = channel;
        _timer = timer;
    }

    bool init(uint8_t brightness) override {
        gpio_set_level(gpio_num_t(_pin), 0);
        gpio_set_direction(gpio_num_t(_pin), GPIO_MODE_OUTPUT);

        ledc_timer_config_t t = {};
        t.speed_mode = LEDC_LOW_SPEED_MODE;
        t.duty_resolution = LEDC_TIMER_9_BIT;
        t.timer_num = _timer;
        t.freq_hz = _freq;
        t.clk_cfg = LEDC_USE_RC_FAST_CLK;
        if (ledc_timer_config(&t) != ESP_OK) return false;

        ledc_channel_config_t c = {};
        c.gpio_num = _pin;
        c.speed_mode = LEDC_LOW_SPEED_MODE;
        c.channel = _channel;
        c.timer_sel = _timer;
        c.duty = 0;
        c.hpoint = 0;
        c.sleep_mode = LEDC_SLEEP_MODE_KEEP_ALIVE;
        if (ledc_channel_config(&c) != ESP_OK) return false;
        _ok = true;
        setBrightness(brightness);
        return true;
    }

    void setBrightness(uint8_t brightness) override {
        if (!_ok) return;
        uint32_t duty = brightness == 255 ? (1u << 9) : uint32_t(brightness) * 2u;
        ledc_set_duty(LEDC_LOW_SPEED_MODE, _channel, duty);
        ledc_update_duty(LEDC_LOW_SPEED_MODE, _channel);
    }

private:
    int _pin = -1;
    uint32_t _freq = 1000;
    ledc_channel_t _channel = LEDC_CHANNEL_7;
    ledc_timer_t _timer = LEDC_TIMER_3;
    bool _ok = false;
};
