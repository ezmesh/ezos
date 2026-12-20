#include "contours.h"
#include "generated/contour_tables.h"

#include <Arduino.h>
#include <Preferences.h>
#include <esp_heap_caps.h>
#include <cstring>

namespace contours {

namespace {

constexpr int W = kContourW;
constexpr int H = kContourH;
constexpr int kInkR = 10, kInkG = 14, kInkB = 16;  // #0A0E10

// Palettes stored byte-swapped, ready for the LGFX sprite buffer.
uint16_t s_minor[17];
uint16_t s_major[17];
uint16_t s_logo[16];
uint16_t s_ink565 = 0;
uint16_t s_accent565 = 0;
bool s_paletteReady = false;

const uint32_t* s_field = kContourField;
uint32_t* s_psramField = nullptr;

uint8_t s_deskFloor[H];
uint8_t s_bootFloor[H];
bool s_floorsReady = false;

Stats s_stats = {};

inline uint16_t rgb565(int r, int g, int b) {
    return (uint16_t)(((r >> 3) << 11) | ((g >> 2) << 5) | (b >> 3));
}
inline uint16_t swap16(uint16_t v) { return (uint16_t)((v >> 8) | (v << 8)); }

// JS `x >> 4` on a double: ToInt32 truncates toward zero, then an
// arithmetic shift. Reproduced so palettes match the boards bit-for-bit.
inline int jsShr4(double x) { return ((int32_t)x) >> 4; }

void buildFloors() {
    for (int y = 0; y < H; y++) {
        s_deskFloor[y] = y >= 162 ? 9 : 0;
        int d = abs(y - 120) - 58;
        if (d < 0) d = 0;
        int f = 16 - d;
        s_bootFloor[y] = (uint8_t)(f < 0 ? 0 : f);
    }
    s_floorsReady = true;
}

}  // namespace

uint16_t phaseForMillis(uint32_t ms) {
    // t = floor(ms * 2.048) mod 16384, in integers.
    return (uint16_t)(((uint64_t)ms * 2048 / 1000) & 16383);
}

uint32_t wallpaperTimeMs(uint32_t ms) {
    // Same clock as the Desktop's contour_time() in lua/screens/desktop.lua:
    // real time scaled by min(wall_fps, 12) / 48, so the boot splash drifts
    // at the Desktop's speed and the Desktop's first frame continues it.
    static int32_t fps = -1;
    if (fps < 0) {
        fps = 4;
        Preferences p;
        if (p.begin("lua_storage", true)) {
            if (p.isKey("wall_fps")) {
                if (p.getType("wall_fps") == PT_STR) {
                    fps = p.getString("wall_fps", "4").toInt();
                } else if (p.getType("wall_fps") == PT_I32) {
                    fps = p.getInt("wall_fps", 4);
                }
            }
            p.end();
        }
        if (fps < 0) fps = 0;
        if (fps > 12) fps = 12;
    }
    return (uint32_t)((uint64_t)ms * fps / 48);
}

void setAccent(uint32_t acc, uint32_t deep) {
    const int ink[3] = {kInkR, kInkG, kInkB};
    const int a[3] = {(int)(acc >> 16) & 255, (int)(acc >> 8) & 255, (int)acc & 255};
    const int dp[3] = {(int)(deep >> 16) & 255, (int)(deep >> 8) & 255, (int)deep & 255};

    // Two 17-entry tables: line colour (accent faded into ink by m) then
    // alpha 0..16 fading that colour back to ink.
    const double mix[2] = {0.11, 0.19};
    for (int p = 0; p < 2; p++) {
        double c[3];
        for (int k = 0; k < 3; k++) c[k] = ink[k] + (a[k] - ink[k]) * mix[p];
        uint16_t* lut = p == 0 ? s_minor : s_major;
        for (int al = 0; al <= 16; al++) {
            int ch[3];
            for (int k = 0; k < 3; k++) ch[k] = ink[k] + jsShr4((c[k] - ink[k]) * (16 - al));
            lut[al] = swap16(rgb565(ch[0], ch[1], ch[2]));
        }
    }

    // Logo ramp: ink -> deep (0..7), deep -> accent (7..12), accent -> 75% white.
    for (int k = 0; k < 16; k++) {
        int ch[3];
        for (int i = 0; i < 3; i++) {
            double v;
            if (k <= 7)       v = ink[i] + (dp[i] - ink[i]) * (k / 7.0);
            else if (k <= 12) v = dp[i] + (a[i] - dp[i]) * ((k - 7) / 5.0);
            else              v = a[i] + (255 - a[i]) * ((k - 12) / 3.0 * 0.75);
            ch[i] = (int)floor(v + 0.5);
        }
        s_logo[k] = swap16(rgb565(ch[0], ch[1], ch[2]));
    }
    s_ink565 = rgb565(kInkR, kInkG, kInkB);
    s_accent565 = rgb565(a[0], a[1], a[2]);
    s_paletteReady = true;
}

void loadAccentFromPrefs() {
    uint32_t acc = 0x7FE3C4, deep = 0x1F8A7A;
    Preferences p;
    if (p.begin("lua_storage", true)) {
        if (p.isKey("accent_color") && p.getType("accent_color") == PT_I32) {
            int32_t c = p.getInt("accent_color", 0);
            if (c > 0 && c <= 0xFFFF) {
                int r = (c >> 11) & 31, g = (c >> 5) & 63, b = c & 31;
                r = (r << 3) | (r >> 2); g = (g << 2) | (g >> 4); b = (b << 3) | (b >> 2);
                acc = ((uint32_t)r << 16) | (g << 8) | b;
                // Deep shade: 55% of the way from ink to the accent. The
                // design derives it per preset; this is an approximation
                // until the accent rework lands real deep shades.
                int dr = kInkR + (r - kInkR) * 55 / 100;
                int dg = kInkG + (g - kInkG) * 55 / 100;
                int db = kInkB + (b - kInkB) * 55 / 100;
                deep = ((uint32_t)dr << 16) | (dg << 8) | db;
            }
        }
        p.end();
    }
    setAccent(acc, deep);
}

void setTablesInPsram(bool psram) {
    if (psram) {
        if (!s_psramField) {
            s_psramField = (uint32_t*)heap_caps_malloc(sizeof(kContourField), MALLOC_CAP_SPIRAM);
            if (s_psramField) memcpy(s_psramField, kContourField, sizeof(kContourField));
        }
        if (s_psramField) s_field = s_psramField;
    } else {
        s_field = kContourField;
        if (s_psramField) {
            heap_caps_free(s_psramField);
            s_psramField = nullptr;
        }
    }
}

bool tablesInPsram() { return s_field != kContourField; }

const uint8_t* deskFloor() { if (!s_floorsReady) buildFloors(); return s_deskFloor; }
const uint8_t* bootFloor() { if (!s_floorsReady) buildFloors(); return s_bootFloor; }

uint16_t inkColor565() { if (!s_paletteReady) loadAccentFromPrefs(); return s_ink565; }
uint16_t accentColor565() { if (!s_paletteReady) loadAccentFromPrefs(); return s_accent565; }

void render(uint16_t* dst, uint16_t t, const uint8_t* rowFloor, uint8_t fade) {
    if (!dst) return;
    if (!s_paletteReady) loadAccentFromPrefs();
    const uint32_t t0 = micros();

    const uint16_t* minor = s_minor;
    const uint16_t* major = s_major;
    const uint16_t bg = s_minor[16];
    const uint32_t* field = s_field;

    for (int y = 0; y < H; y++) {
        uint32_t lo = rowFloor ? rowFloor[y] : 0;
        if (fade > lo) lo = fade;
        uint16_t* out = dst + y * W;
        const uint32_t* src = field + y * W;
        if (lo >= 16) {
            for (int x = 0; x < W; x++) out[x] = bg;
            continue;
        }
        for (int x = 0; x < W; x++) {
            const uint32_t e = src[x];
            uint32_t v = (e & 0xFFFF) + t;
            uint32_t ph = v & 4095;
            uint32_t n = v >> 12;
            if (ph > 2048) { ph = 4096 - ph; n++; }
            uint32_t a = (ph * (e >> 16)) >> 12;
            if (a < lo) a = lo;
            out[x] = a >= 16 ? bg : ((n & 3) == 0 ? major : minor)[a];
        }
    }

    const uint32_t dt = micros() - t0;
    s_stats.frames++;
    s_stats.lastRenderUs = dt;
    s_stats.avgRenderUs = s_stats.avgRenderUs ? (s_stats.avgRenderUs * 7 + dt) / 8 : dt;
    if (dt > s_stats.maxRenderUs) s_stats.maxRenderUs = dt;
}

void drawLogo(uint16_t* dst, int x0, int y0) {
    if (!dst) return;
    if (!s_paletteReady) loadAccentFromPrefs();
    for (int y = 0; y < kLogo4H; y++) {
        int sy = y0 + y;
        if (sy < 0 || sy >= H) continue;
        for (int x = 0; x < kLogo4W; x++) {
            int sx = x0 + x;
            if (sx < 0 || sx >= W) continue;
            int i = y * kLogo4W + x;
            uint8_t b = kLogo4[i >> 1];
            uint8_t lv = (i & 1) ? (b & 15) : (b >> 4);
            // Level 0 is ink: leave whatever the field drew there.
            if (lv) dst[sy * W + sx] = s_logo[lv];
        }
    }
}

Stats& stats() { return s_stats; }

}  // namespace contours
