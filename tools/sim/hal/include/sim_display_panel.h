// Simulator LGFX device: LovyanGFX's SDL panel (Panel_sdl), sized from the
// simulator config instead of the T-Deck's fixed 320x240. Selected by
// -DEZ_DISPLAY_PANEL_HEADER (see display.h).
//
// The ST7789 is mounted portrait and the firmware turns it landscape with
// setRotation(1). The SDL panel is created landscape already, so rotation
// requests are mapped to 0 and width()/height() report the configured
// landscape size.
#pragma once

#include <LovyanGFX.hpp>
#include "sim_config.h"

class LGFX : public lgfx::LGFX_Device {
    lgfx::Panel_sdl _panel_instance;

public:
    LGFX() {
        auto cfg = _panel_instance.config();
        cfg.memory_width = cfg.panel_width = sim::config().width;
        cfg.memory_height = cfg.panel_height = sim::config().height;
        cfg.offset_rotation = 0;
        _panel_instance.config(cfg);
        _panel_instance.setScaling(sim::config().zoom, sim::config().zoom);
        _panel_instance.setWindowTitle("ezOS simulator");
        setPanel(&_panel_instance);
    }

    void setWriteFreq(uint32_t) {}
    void setRotation(uint_fast8_t) { lgfx::LGFX_Device::setRotation(0); }
};
