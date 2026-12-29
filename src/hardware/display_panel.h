// LGFX device for the T-Deck Plus: ST7789 320x240 on SPI2, AW9364
// backlight. Included by display.h (see EZ_DISPLAY_PANEL_HEADER there).
#pragma once

#include <LovyanGFX.hpp>
#include "../config.h"
#include "backlight_light.h"

// LovyanGFX display configuration for T-Deck Plus (ST7789)
class LGFX : public lgfx::LGFX_Device {
    lgfx::Panel_ST7789 _panel_instance;
    lgfx::Bus_SPI _bus_instance;
    BacklightLight _light_instance;  // AW9364 pulse-count dimming on GPIO42

public:
    LGFX() {
        // SPI bus configuration
        {
            auto cfg = _bus_instance.config();
            cfg.spi_host = SPI2_HOST;
            cfg.spi_mode = 0;
            cfg.freq_write = 40000000;
            cfg.freq_read = 16000000;
            cfg.spi_3wire = false;
            cfg.use_lock = true;
            cfg.dma_channel = SPI_DMA_CH_AUTO;
            cfg.pin_sclk = TFT_SCLK;
            cfg.pin_mosi = TFT_MOSI;
            cfg.pin_miso = TFT_MISO;
            cfg.pin_dc = TFT_DC;
            _bus_instance.config(cfg);
            _panel_instance.setBus(&_bus_instance);
        }

        // Panel configuration for T-Deck Plus (ST7789 320x240)
        {
            auto cfg = _panel_instance.config();
            cfg.pin_cs = TFT_CS;
            cfg.pin_rst = -1;           // No hardware reset (controlled by power)
            cfg.pin_busy = -1;
            cfg.memory_width = 240;     // ST7789 native width
            cfg.memory_height = 320;    // ST7789 native height
            cfg.panel_width = 240;      // Visible width (before rotation)
            cfg.panel_height = 320;     // Visible height (before rotation)
            cfg.offset_x = 0;
            cfg.offset_y = 0;
            cfg.offset_rotation = 0;
            cfg.dummy_read_pixel = 8;
            cfg.dummy_read_bits = 1;
            cfg.readable = false;       // ST7789 read can be problematic
            cfg.invert = true;          // ST7789 needs color inversion
            cfg.rgb_order = false;      // BGR order
            cfg.dlen_16bit = false;
            cfg.bus_shared = true;      // Shared SPI with LoRa
            _panel_instance.config(cfg);
        }

        // Backlight configuration
        {
            _light_instance.configure(TFT_BL);
            _panel_instance.setLight(&_light_instance);
        }

        setPanel(&_panel_instance);
    }

    // Change the SPI write clock. Must be called before init(): Bus_SPI
    // computes its clock divider in init() from this config value.
    void setWriteFreq(uint32_t hz) {
        auto cfg = _bus_instance.config();
        cfg.freq_write = hz;
        _bus_instance.config(cfg);
    }
};
