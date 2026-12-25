#include "boot_splash.h"
#include "generated/embedded_assets.h"
#include "hardware/contours.h"
#include "generated/contour_tables.h"
#include <Preferences.h>
#include <cstdio>
#include <cstring>

extern Display* display;  // owned by main.cpp

namespace boot_splash {

// Logo is the 120x28 ezOS.png drawn at 2x scale = 240x56.
constexpr int kLogoNativeW = 120;
constexpr int kLogoNativeH = 28;
constexpr float kLogoScale = 2.0f;
constexpr int kLogoW = (int)(kLogoNativeW * kLogoScale);
constexpr int kLogoH = (int)(kLogoNativeH * kLogoScale);

// Progress bar geometry, measured from the bottom of the logo.
constexpr int kBarW = 180;
constexpr int kBarH = 4;
constexpr int kBarGap = 36;  // vertical gap between logo and bar

// Colors. Background matches the rest of the boot path (black).
constexpr uint16_t kBgColor = 0x0000;            // black
constexpr uint16_t kBarBgColor = 0x2104;         // very dark gray
constexpr uint16_t kBarFgColor = 0x07E0;         // green (matches Colors::FOREGROUND)
constexpr uint16_t kVersionColor = 0x5AAB;       // dim gray-green, less prominent than logo

static int s_completed = 0;
static int s_luaMarks = 0;
static Stats s_stats = {};
static uint32_t s_lastFrameMs = 0;
static char s_versionLine[48];

// Animated splash geometry, from the design board: a 12 px-gap column
// (logo 70, version line 12, bar 4) centred on the 240 px panel.
constexpr int kAnimLogoY = 65;
constexpr int kAnimTextY = 147;
constexpr int kAnimBarY = 171;
constexpr int kAnimBarH = 4;
constexpr uint16_t kAnimTrack = 0x29A7;   // #29353B
constexpr uint16_t kAnimMuted = 0x9554;   // #97AAA4
// C++ init steps fill the bar to this fraction; ez.bench.mark calls in
// boot.lua fill the rest (kLuaMarks expected).
constexpr int kCppShare = 65;
constexpr int kLuaMarks = 8;
constexpr uint32_t kMinFrameGapMs = 60;

static bool readBootAnimPref() {
    Preferences p;
    if (!p.begin("lua_storage", true)) return true;
    bool on = true;
    if (p.isKey("boot_anim")) {
        PreferenceType t = p.getType("boot_anim");
        if (t == PT_STR) on = p.getString("boot_anim", "1") != "0";
        else if (t == PT_U8) on = p.getBool("boot_anim", true);
        else if (t == PT_I32) on = p.getInt("boot_anim", 1) != 0;
    }
    p.end();
    return on;
}
static int s_barX = 0;
static int s_barY = 0;

// Read the user's selected OTA channel from NVS. The Lua side stores
// this as an int under the "lua_storage" namespace (see
// lua/screens/settings/firmware_update.lua); index into CHANNELS where
// 1 = "main", 2 = "test". We re-implement the lookup here in C++ so the
// splash can paint the channel suffix before Lua is up.
static const char* otaChannelLabel() {
    Preferences p;
    if (!p.begin("lua_storage", true)) {
        return "main";  // namespace not yet created -> first boot, default channel
    }
    int idx = p.getInt("ota_channel", 1);
    p.end();
    switch (idx) {
        case 2:  return "test";
        case 1:
        default: return "main";
    }
}

// Build "v<version>" or "v<version> (<channel>)" into `out`.
// The font set only covers printable ASCII, so we keep the format ASCII-only.
static void formatVersionLine(char* out, size_t outLen) {
    const char* channel = otaChannelLabel();
    if (std::strcmp(channel, "main") == 0) {
        std::snprintf(out, outLen, "v%s", EZOS_VERSION);
    } else {
        std::snprintf(out, outLen, "v%s (%s)", EZOS_VERSION, channel);
    }
}

// Animated splash line from the board: "v<version> . rolling-<channel>"
// in Cozette (the separator is Cozette's middle dot, U+00B7).
static void formatBoardVersionLine(char* out, size_t outLen) {
    std::snprintf(out, outLen, "v%s \u00B7 rolling-%s", EZOS_VERSION,
                  otaChannelLabel());
}

static void drawProgress(Display* display) {
    int filled = (kBarW * s_completed) / kTotalSteps;
    if (filled > kBarW) filled = kBarW;
    // Draw the filled portion only; the background bar was drawn once
    // in show() and never gets clobbered.
    if (filled > 0) {
        display->fillRect(s_barX, s_barY, filled, kBarH, kBarFgColor);
    }
}

static int progressPx() {
    int pct = kCppShare * s_completed / kTotalSteps;
    int lua = s_luaMarks > kLuaMarks ? kLuaMarks : s_luaMarks;
    pct += (100 - kCppShare) * lua / kLuaMarks;
    if (pct > 100) pct = 100;
    return kBarW * pct / 100;
}

static void animFrame(Display* display) {
    const uint32_t now = millis();
    const uint32_t t0 = micros();
    LGFX_Sprite& buf = display->getBuffer();
    uint16_t* px = (uint16_t*)buf.getBuffer();
    // Lines rise out of ink over ~1.4 s (one alpha step per 90 ms).
    uint32_t el = (now - s_stats.startMs) / 90;
    uint8_t fade = el >= 16 ? 0 : (uint8_t)(16 - el);
    contours::render(px, contours::phaseForMillis(contours::wallpaperTimeMs(now)), contours::bootFloor(), fade);
    contours::drawLogo(px, (kContourW - kLogo4W) / 2, kAnimLogoY);

    FontSize prevFont = display->getFontSize();
    display->setFontSize(FontSize::MONO);
    const int textW = display->textWidth(s_versionLine);
    display->drawText((kContourW - textW) / 2, kAnimTextY, s_versionLine, kAnimMuted);
    display->setFontSize(prevFont);

    const int bx = (kContourW - kBarW) / 2;
    const int fill = progressPx();
    display->fillRect(bx, kAnimBarY, kBarW, kAnimBarH, kAnimTrack);
    if (fill > 0) display->fillRect(bx, kAnimBarY, fill, kAnimBarH, contours::accentColor565());
    const uint32_t t1 = micros();
    display->flush();
    s_stats.pushUs += micros() - t1;
    s_stats.renderUs += t1 - t0;
    s_stats.frames++;
    s_lastFrameMs = now;
}

void show(Display* display) {
    if (!display) return;

    s_stats = {};
    s_stats.startMs = millis();
    formatVersionLine(s_versionLine, sizeof(s_versionLine));
    // The animated splash is laid out on the contour field's own size;
    // any other panel size (the simulator's --size) gets the static one.
    const bool fieldSized = display->getWidth() == kContourW && display->getHeight() == kContourH;
    if (fieldSized && readBootAnimPref()) {
        s_stats.animated = true;
        s_stats.active = true;
        formatBoardVersionLine(s_versionLine, sizeof(s_versionLine));
        s_completed = 0;
        s_luaMarks = 0;
        contours::loadAccentFromPrefs();
        animFrame(display);
        return;
    }

    const int sw = display->getWidth();
    const int sh = display->getHeight();

    // Clear the framebuffer to black so the logo sits on a clean
    // background regardless of whatever junk was in memory at power-on.
    display->fillRect(0, 0, sw, sh, kBgColor);

    // Center the logo horizontally; place it slightly above center
    // vertically so the progress bar has room beneath without crowding.
    const int logoX = (sw - kLogoW) / 2;
    const int logoY = (sh - kLogoH - kBarGap - kBarH) / 2;

    // Decode the PNG straight into the display's off-screen buffer.
    // LovyanGFX's drawPng handles RGBA PNGs and respects alpha by
    // blending against whatever is already in the buffer (which we
    // just cleared to black, matching the logo's intended background).
    LGFX_Sprite& buf = display->getBuffer();
    buf.drawPng(kBootLogoPng, kBootLogoPngLen,
                logoX, logoY,
                kLogoW, kLogoH,
                0, 0,
                kLogoScale, kLogoScale);

    // Version line, centered between the logo and the progress bar.
    // Drawn before the progress bar so it shares the same kBarGap budget
    // (36 px) without nudging anything else around.
    char versionLine[48];
    formatVersionLine(versionLine, sizeof(versionLine));
    FontSize prevFont = display->getFontSize();
    display->setFontSize(FontSize::SMALL_AA);
    const int textW = display->textWidth(versionLine);
    const int textH = display->getFontHeight();
    const int textX = (sw - textW) / 2;
    const int textY = logoY + kLogoH + (kBarGap - textH) / 2;
    display->drawText(textX, textY, versionLine, kVersionColor);
    display->setFontSize(prevFont);

    // Progress bar background. Drawn once; step() only repaints the
    // filled portion so we don't have to rebuild the whole splash.
    s_barX = (sw - kBarW) / 2;
    s_barY = logoY + kLogoH + kBarGap;
    display->fillRect(s_barX, s_barY, kBarW, kBarH, kBarBgColor);

    s_completed = 0;
    drawProgress(display);
    display->flush();
}

void step(Display* display) {
    if (!display) return;
    if (s_completed >= kTotalSteps) return;
    s_completed++;
    if (s_stats.animated) {
        if (s_stats.active) animFrame(display);
        return;
    }
    drawProgress(display);
    display->flush();
}

void tick(bool advance) {
    if (!s_stats.active || !display) return;
    if (advance) s_luaMarks++;
    if (millis() - s_lastFrameMs < kMinFrameGapMs) return;
    animFrame(display);
}

void finish() {
    if (!s_stats.active) return;
    s_stats.active = false;
    s_stats.endMs = millis();
}

const Stats& stats() { return s_stats; }

}  // namespace boot_splash
