#pragma once

#include <cstdint>

// Animated contour field ("live wallpaper") shared by the boot splash and
// the "new" Desktop. Port of the design board algorithm: per pixel
// v = h + t, a line wherever v crosses a multiple of 4096, alpha from the
// distance to the crossing scaled by 1/|grad h|, 17-entry palettes (every
// 4th line uses the brighter one). The height/slope field is generated on
// first use into PSRAM (contour_field.cpp, ~300 KB); the logo is baked at
// build time by tools/contours/gen_contours.py.
//
// Everything here runs on the loop() task; nothing is thread-safe.
namespace contours {

// Phase in 0..16383 derived from millis() since power-on, so the splash
// and the Desktop show the same field position at the same moment.
uint16_t phaseForMillis(uint32_t ms);
// Wallpaper clock shared with the Desktop: ms scaled by min(wall_fps,12)/48.
uint32_t wallpaperTimeMs(uint32_t ms);

// Rebuild the two line palettes (and the logo ramp) from an accent colour.
// accent/deep are 0xRRGGBB. Cheap; call whenever the accent changes.
void setAccent(uint32_t accentRgb, uint32_t deepRgb);

// Read accent_color from NVS (lua_storage namespace, RGB565 int) and call
// setAccent. Falls back to mint #7FE3C4 / deep #1F8A7A when unset.
void loadAccentFromPrefs();

// Render the field into a 320x240 LGFX-order (byte-swapped RGB565)
// buffer. `rowFloor` (240 entries, 0..16) raises the minimum alpha per
// row, 16 = solid ink; nullptr = no floor. `fade` (0..16) is a global
// floor used by the splash fade-in. Rows whose floor is 16 are filled
// with the ink colour without touching the tables.
// `style` picks the per-pixel shading (see Style); the boot splash
// always passes Lines.
enum Style : uint8_t { Lines = 0, Terraces = 1, Ripple = 2, Dither = 3, kStyleCount = 4 };
void render(uint16_t* dst, uint16_t phase, const uint8_t* rowFloor, uint8_t fade,
            Style style = Lines);

// render() for a framebuffer of any size. The field is baked at
// kContourW x kContourH; at that size this is render(). Other sizes (the
// simulator's --size) render into a scratch buffer and tile it, so a
// larger panel repeats the field and a smaller one shows its top-left.
void renderInto(uint16_t* dst, int dstW, int dstH, uint16_t phase,
                const uint8_t* rowFloor, uint8_t fade, Style style = Lines);

// Style names as used by the wall_style pref ("lines", "terraces",
// "ripple", "dither"). styleFromName returns Lines for unknown names.
const char* styleName(Style s);
Style styleFromName(const char* name);

// Draw the 4-bit logo coloured with the accent ramp at (x, y).
void drawLogo(uint16_t* dst, int x, int y);

// Ink (background) colour in plain RGB565 and the accent in RGB565, for
// callers that draw chrome (progress bar) around the field.
uint16_t inkColor565();
uint16_t accentColor565();

// Generate the field into PSRAM if that has not been tried yet. render()
// calls this itself; calling it early moves the cost out of the first
// frame. Returns false when the PSRAM allocation failed, in which case
// render() fills plain ink.
bool ensureField();
bool fieldReady();

// Desktop row floor: 0 above the dock, 9 from row 162 down.
const uint8_t* deskFloor();
// Splash row floor: clears the band behind the logo and progress bar.
const uint8_t* bootFloor();

struct Stats {
    uint32_t frames;          // frames rendered since boot
    uint32_t lastRenderUs;    // last field computation
    uint32_t avgRenderUs;     // EMA (1/8) of field computation
    uint32_t maxRenderUs;
    uint32_t generateUs;      // one-off field generation (incl. allocation)
    uint32_t generateStepUs[5];  // per step: noise, warp, blur, upsample, slope
    // Per-style render time (EMA 1/8 and max), indexed by Style.
    uint32_t styleAvgUs[kStyleCount];
    uint32_t styleMaxUs[kStyleCount];
    uint32_t styleFrames[kStyleCount];
};
Stats& stats();

}  // namespace contours
