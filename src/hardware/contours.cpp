#include "contours.h"
#include "contour_field.h"
#include "generated/contour_tables.h"

#include <Arduino.h>
#include <Preferences.h>
#include <esp_heap_caps.h>
#include <esp_random.h>
#include <bootloader_random.h>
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
// Terraces: four band shades per row-floor level (0..16), each shade
// faded toward ink by the floor so the dock band dims like Lines does.
uint16_t s_terrace[17][4];
// Dither: lit colour for minor / major bands.
uint16_t s_ditherMinor = 0, s_ditherMajor = 0;
uint16_t s_ink565 = 0;
uint16_t s_accent565 = 0;
bool s_paletteReady = false;

static_assert(W == contour_field::W && H == contour_field::H, "field size mismatch");

// Generated once, on first use, into PSRAM. nullptr after a failed
// allocation: render() then fills plain ink.
uint32_t* s_field = nullptr;
bool s_fieldTried = false;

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
    // a fixed 1/12 of real time, independent of the wall_fps frame rate, so
    // the boot splash drifts at the Desktop's speed and the Desktop's first
    // frame continues it.
    return ms / 12;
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
    // Terrace shades: accent mixed into ink at 3..15%, ordered so
    // neighbouring bands always differ (band index & 3 -> shade).
    const double tmix[4] = {0.03, 0.08, 0.15, 0.08};
    for (int f = 0; f <= 16; f++) {
        for (int b = 0; b < 4; b++) {
            int ch[3];
            for (int k = 0; k < 3; k++)
                ch[k] = ink[k] + (int)((a[k] - ink[k]) * tmix[b] * (16 - f) / 16.0);
            s_terrace[f][b] = swap16(rgb565(ch[0], ch[1], ch[2]));
        }
    }
    {
        int c1[3], c2[3];
        for (int k = 0; k < 3; k++) {
            c1[k] = ink[k] + (int)((a[k] - ink[k]) * 0.16);
            c2[k] = ink[k] + (int)((a[k] - ink[k]) * 0.30);
        }
        s_ditherMinor = swap16(rgb565(c1[0], c1[1], c1[2]));
        s_ditherMajor = swap16(rgb565(c2[0], c2[1], c2[2]));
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

namespace {
uint32_t s_markUs = 0;
void markStep(int step) {
    const uint32_t now = micros();
    if (step >= 1 && step <= 5) s_stats.generateStepUs[step - 1] = now - s_markUs;
    s_markUs = now;
}
}  // namespace

// Seed for this boot: pref wall_seed (lua_storage, string or int) when it
// is a nonzero number, otherwise a fresh hardware-random seed, so every
// boot shows a different landscape. The field is generated before WiFi
// or BT is up, when esp_random() alone is deterministic, so the SAR ADC
// entropy source is switched on around the read.
uint32_t pickSeed() {
    Preferences p;
    if (p.begin("lua_storage", true)) {
        uint32_t v = 0;
        if (p.isKey("wall_seed")) {
            PreferenceType t = p.getType("wall_seed");
            if (t == PT_STR) v = strtoul(p.getString("wall_seed", "0").c_str(), nullptr, 10);
            else if (t == PT_I32) v = (uint32_t)p.getInt("wall_seed", 0);
        }
        p.end();
        if (v != 0) return v;
    }
    bootloader_random_enable();
    uint32_t r = esp_random();
    bootloader_random_disable();
    return r ? r : contour_field::kDefaultSeed;
}

bool ensureField() {
    if (s_fieldTried) return s_field != nullptr;
    s_fieldTried = true;
    contour_field::setSeed(pickSeed());
    const uint32_t t0 = micros();
    auto* field = (uint32_t*)heap_caps_malloc(sizeof(uint32_t) * W * H, MALLOC_CAP_SPIRAM);
    auto* scratch = (float*)heap_caps_malloc(sizeof(float) * contour_field::kScratchFloats,
                                             MALLOC_CAP_SPIRAM);
    if (field && scratch) {
        s_markUs = micros();
        contour_field::generate(field, scratch, markStep);
        s_field = field;
    } else {
        heap_caps_free(field);
    }
    heap_caps_free(scratch);
    s_stats.generateUs = micros() - t0;
    return s_field != nullptr;
}

bool fieldReady() { return s_field != nullptr; }

const uint8_t* deskFloor() { if (!s_floorsReady) buildFloors(); return s_deskFloor; }
const uint8_t* bootFloor() { if (!s_floorsReady) buildFloors(); return s_bootFloor; }

uint16_t inkColor565() { if (!s_paletteReady) loadAccentFromPrefs(); return s_ink565; }
uint16_t accentColor565() { if (!s_paletteReady) loadAccentFromPrefs(); return s_accent565; }

namespace {

// 4x4 ordered-dither (Bayer) thresholds, 0..15.
constexpr uint8_t kBayer[4][4] = {
    {0, 8, 2, 10}, {12, 4, 14, 6}, {3, 11, 1, 9}, {15, 7, 13, 5}};

struct RowCtx {
    uint16_t* out;
    const uint32_t* src;
    uint32_t t;
    uint32_t lo;      // row alpha floor 0..15
    uint32_t majorK;  // band index offset that selects the bright line
    int y;
};

// One loop per style, picked once per frame through a function pointer,
// so the per-pixel loop carries no style branch.

// Lines and Ripple: line where v crosses a multiple of 4096, alpha from
// the distance scaled by the inverse slope, every 4th line brighter.
// Ripple only differs in majorK, which moves with time.
void rowLines(const RowCtx& c) {
    const uint16_t* minor = s_minor;
    const uint16_t* major = s_major;
    const uint16_t bg = s_minor[16];
    for (int x = 0; x < W; x++) {
        const uint32_t e = c.src[x];
        uint32_t v = (e & 0xFFFF) + c.t;
        uint32_t ph = v & 4095;
        uint32_t n = v >> 12;
        if (ph > 2048) { ph = 4096 - ph; n++; }
        uint32_t a = (ph * (e >> 16)) >> 12;
        if (a < c.lo) a = c.lo;
        c.out[x] = a >= 16 ? bg : (((n + c.majorK) & 3) == 0 ? major : minor)[a];
    }
}

// Terraces: each band between two lines is filled with one of four
// accent shades (hypsometric tint), with a thin edge line at crossings.
void rowTerraces(const RowCtx& c) {
    const uint16_t* shade = s_terrace[c.lo];
    const uint16_t* edge = s_major + 8;
    // The shades already carry the row floor; edges only show where the
    // floor would not hide them (alpha < 3), so no per-pixel clamp.
    const uint32_t edgeMax = c.lo < 3 ? 3 : 0;
    for (int x = 0; x < W; x++) {
        const uint32_t e = c.src[x];
        uint32_t v = (e & 0xFFFF) + c.t;
        uint32_t ph = v & 4095;
        uint32_t d = ph > 2048 ? 4096 - ph : ph;
        uint32_t a = (d * (e >> 16)) >> 12;
        c.out[x] = a < edgeMax ? edge[a] : shade[(v >> 12) & 3];
    }
}

// Dither: the line alpha is thresholded against a 4x4 Bayer matrix, so
// lines become a two-colour halftone that thins out with distance.
void rowDither(const RowCtx& c) {
    // Fold the row floor into the thresholds: max(a, lo) <= t is the
    // same as a <= t when lo <= t, and never true otherwise.
    const uint8_t* b = kBayer[c.y & 3];
    int32_t thr[4];
    for (int i = 0; i < 4; i++) thr[i] = c.lo <= b[i] ? b[i] : -1;
    const uint16_t bg = s_minor[16];
    // Indexed by the line number & 3 after rounding: entry 0 is major.
    const uint16_t lit[4] = {s_ditherMajor, s_ditherMinor, s_ditherMinor, s_ditherMinor};
    for (int x = 0; x < W; x++) {
        const uint32_t e = c.src[x];
        uint32_t v = (e & 0xFFFF) + c.t + 2048;  // +half band: round to nearest line
        int32_t d = (int32_t)(v & 4095) - 2048;
        uint32_t ph = d < 0 ? -d : d;
        // Half the Lines slope factor: a wider halo for the halftone.
        int32_t a = (int32_t)((ph * (e >> 16)) >> 13);
        c.out[x] = a <= thr[x & 3] ? lit[(v >> 12) & 3] : bg;
    }
}

using RowFn = void (*)(const RowCtx&);
constexpr RowFn kRowFns[kStyleCount] = {rowLines, rowTerraces, rowLines, rowDither};
constexpr const char* kStyleNames[kStyleCount] = {"lines", "terraces", "ripple", "dither"};

}  // namespace

const char* styleName(Style s) { return s < kStyleCount ? kStyleNames[s] : kStyleNames[0]; }

Style styleFromName(const char* name) {
    if (name)
        for (int i = 0; i < kStyleCount; i++)
            if (strcmp(name, kStyleNames[i]) == 0) return (Style)i;
    return Lines;
}

void render(uint16_t* dst, uint16_t t, const uint8_t* rowFloor, uint8_t fade, Style style) {
    if (!dst) return;
    if (!s_paletteReady) loadAccentFromPrefs();
    if (style >= kStyleCount) style = Lines;
    const uint32_t t0 = micros();

    const uint16_t bg = s_minor[16];
    ensureField();
    const uint32_t* field = s_field;
    const RowFn fn = kRowFns[style];

    RowCtx c;
    c.t = t;
    // Ripple: the bright line steps one band down every 2048 phase
    // units, so it travels against the drift (t spans 4 bands per cycle).
    c.majorK = style == Ripple ? 3u * ((uint32_t)t >> 11) : 0;

    for (int y = 0; y < H; y++) {
        uint32_t lo = rowFloor ? rowFloor[y] : 0;
        if (fade > lo) lo = fade;
        uint16_t* out = dst + y * W;
        if (lo >= 16 || !field) {
            for (int x = 0; x < W; x++) out[x] = bg;
            continue;
        }
        c.out = out;
        c.src = field + y * W;
        c.lo = lo;
        c.y = y;
        fn(c);
    }

    const uint32_t dt = micros() - t0;
    s_stats.frames++;
    s_stats.lastRenderUs = dt;
    s_stats.avgRenderUs = s_stats.avgRenderUs ? (s_stats.avgRenderUs * 7 + dt) / 8 : dt;
    if (dt > s_stats.maxRenderUs) s_stats.maxRenderUs = dt;
    uint32_t& sa = s_stats.styleAvgUs[style];
    sa = sa ? (sa * 7 + dt) / 8 : dt;
    if (dt > s_stats.styleMaxUs[style]) s_stats.styleMaxUs[style] = dt;
    s_stats.styleFrames[style]++;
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

void renderInto(uint16_t* dst, int dstW, int dstH, uint16_t phase,
                const uint8_t* rowFloor, uint8_t fade, Style style) {
    if (!dst || dstW <= 0 || dstH <= 0) return;
    if (dstW == W && dstH == H) {
        render(dst, phase, rowFloor, fade, style);
        return;
    }
    static uint16_t* scratch = nullptr;
    if (!scratch) {
        scratch = (uint16_t*)heap_caps_malloc((size_t)W * H * 2, MALLOC_CAP_SPIRAM);
        if (!scratch) return;
    }
    render(scratch, phase, rowFloor, fade, style);
    for (int y = 0; y < dstH; y++) {
        const uint16_t* src = scratch + (size_t)(y % H) * W;
        uint16_t* out = dst + (size_t)y * dstW;
        for (int x = 0; x < dstW; x += W) {
            int n = dstW - x < W ? dstW - x : W;
            memcpy(out + x, src, (size_t)n * 2);
        }
    }
}

}  // namespace contours
