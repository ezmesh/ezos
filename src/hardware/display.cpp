#include "display.h"
#include "sd_manager.h"
#include <cstring>
#include <Arduino.h>
#include <SD.h>
#include <SPI.h>
#include "../fonts/Spleen6x12.h"
#include "../fonts/Spleen8x16.h"
#include "../fonts/Spleen12x24.h"
#include "../fonts/Spleen16x32.h"
#include "../fonts/Cozette6x13.h"
#include "../fonts/ArkPixel10.h"
#include "../fonts/ArkPixel12.h"
#include "../fonts/ArkPixel16.h"
#include "../config.h"
#include "../fonts/emoji_glyphs.h"
#include "../util/emoji_text.h"
#include <Preferences.h>

// Word fonts. Every text role is a 1-bit bitmap font: Ark Pixel
// (TakWolf, OFL) 10/12/16 px proportional for words, Cozette 6x13 and
// Spleen for machine data. Nothing is antialiased, so text is a plain
// LovyanGFX bitmap blit. The legacy "_aa" and "next" size names resolve
// to the Ark sizes so callers written for the old AA packs keep working.
//
// Large text (Display > Text size) moves every word size one step up
// (10 -> 12, 12 -> 16) and swaps Cozette 6x13 for Spleen 8x16; Extra large
// moves them two steps (up to Spleen 12x24).
struct BitmapFace {
    const lgfx::GFXfont* font;
    uint8_t height;   // cell height (ascent + descent of the ASCII set)
};
static const BitmapFace ARK10 = { &ArkPixel10, 10 };
static const BitmapFace ARK12 = { &ArkPixel12, 12 };
static const BitmapFace ARK16 = { &ArkPixel16, 16 };
static const BitmapFace COZETTE = { &Cozette6x13, 13 };
static const BitmapFace SPLEEN16 = { &Spleen8x16, 16 };
static const BitmapFace SPLEEN24 = { &Spleen12x24, 24 };

// Font metrics for each bitmap size slot. All four bitmap mono sizes
// are now Spleen (Frederic Cambus, BSD-2), pixel-native with no TTF
// rasterisation — glyphs are hand-tuned per size, no AA, no hinting
// artifacts. One consistent family across the scale.
static const FontMetrics FONT_METRICS[] = {
    { 6,  12, &Spleen6x12 },   // TINY:    6x12  pixel mono
    { 8,  16, &Spleen8x16 },   // SMALL:   8x16  pixel mono
    { 12, 24, &Spleen12x24 },  // MEDIUM:  12x24 pixel mono
    { 16, 32, &Spleen16x32 },  // LARGE:   16x32 pixel mono
};

Display::Display() : _buffer(&_lcd) {
}

// Read an integer-valued Lua pref from NVS before Lua is up. Lua's
// ez.storage.set_pref stores numbers as integers and strings as PT_STR
// depending on what the caller passed, so accept both.
int Display::readLuaPrefInt(const char* key, int def) {
    Preferences p;
    if (!p.begin("lua_storage", true)) return def;
    int v = def;
    if (p.isKey(key)) {
        switch (p.getType(key)) {
            case PT_I8:  v = p.getChar(key, def); break;
            case PT_U8:  v = p.getUChar(key, def); break;
            case PT_I16: v = p.getShort(key, def); break;
            case PT_U16: v = p.getUShort(key, def); break;
            case PT_I32: v = p.getInt(key, def); break;
            case PT_U32: v = (int)p.getUInt(key, def); break;
            case PT_STR: {
                String s = p.getString(key, "");
                if (s.length() > 0) v = s.toInt();
                break;
            }
            default: break;
        }
    }
    p.end();
    return v;
}

// Mirror of LovyanGFX's FreqToClockDiv(): SPI clock = APB / ((pre+1)*(n+1)),
// so requests are rounded down to APB/n. Used only for reporting.
static uint32_t effectiveSpiHz(uint32_t apb, uint32_t hz) {
    if (apb <= hz) return apb;
    uint32_t n = apb / (1 + hz);
    uint32_t pre = n / 64u;
    n = n / (pre + 1);
    return apb / ((pre + 1) * (n + 1));
}

bool Display::init() {
    if (_initialized) {
        return true;
    }

    Serial.println("Display: Starting LCD init...");

    // SPI write clock: pref disp_spi_mhz (40/60/80) overrides the build
    // default. Anything else falls back to the default.
    int mhz = readLuaPrefInt("disp_spi_mhz", EZ_DISP_SPI_MHZ);
    if (mhz != 40 && mhz != 60 && mhz != 80) mhz = EZ_DISP_SPI_MHZ;
    _spiRequestedMhz = (uint32_t)mhz;
    _lcd.setWriteFreq((uint32_t)mhz * 1000000u);
    _spiEffectiveHz = effectiveSpiHz(getApbFrequency(), (uint32_t)mhz * 1000000u);
    Serial.printf("Display: SPI write clock %d MHz requested, %lu Hz effective\n",
                  mhz, (unsigned long)_spiEffectiveHz);

    // Initialize the LCD
    _lcd.init();
    Serial.println("Display: LCD init done");

    // Set rotation (1 = landscape, screen right of keyboard)
    _lcd.setRotation(1);
    _width = _lcd.width();
    _height = _lcd.height();
    Serial.println("Display: Rotation set to landscape");

    // Keep backlight off while we clear the screen to avoid showing garbage
    _lcd.setBrightness(0);

    // Clear screen first (before turning on backlight)
    _lcd.fillScreen(Colors::BACKGROUND);
    Serial.println("Display: Screen cleared");

    // Now turn on backlight
    _lcd.setBrightness(255);
    Serial.println("Display: Backlight on");

    // Create sprite buffer for double-buffering (uses PSRAM if available)
    _buffer.setColorDepth(16);
    void* psram = _buffer.createSprite(_width, _height);
    if (!psram) {
        Serial.println("Display: WARNING - Sprite buffer failed, using direct mode");
        // Continue anyway - will work but may flicker
    } else {
        Serial.printf("Display: Sprite buffer created (%dx%d)\n", _width, _height);
    }
    _buffer.fillSprite(Colors::BACKGROUND);

    // Set default font (FreeMono - true monospace)
    setFontSize(FontSize::MEDIUM);
    _buffer.setTextSize(1);

    // LovyanGFX defaults textWrap to on, which silently wraps bitmap-font
    // draw_text calls that run past the panel's right edge to the next
    // line. Disable on both axes so draw_text is always a straight
    // single-line blit and callers are in charge of clipping.
    _buffer.setTextWrap(false, false);

    setDirtyFlush(readLuaPrefInt("disp_dirty", EZ_DISP_DIRTY) != 0);
    setDmaFlush(readLuaPrefInt("disp_dma", EZ_DISP_DMA) != 0);

    _initialized = true;
    Serial.println("Display: Initialization complete");

    return true;
}

void Display::clear() {
    _buffer.fillSprite(Colors::BACKGROUND);
}

void Display::setDirtyFlush(bool on) {
    if (on && !_shadow) {
        _shadow = (uint16_t*)heap_caps_malloc((size_t)_width * _height * 2,
                                              MALLOC_CAP_SPIRAM);
        if (!_shadow) {
            Serial.println("Display: no PSRAM for flush shadow, dirty flush off");
            on = false;
        }
    }
    if (!on && _shadow) {
        heap_caps_free(_shadow);
        _shadow = nullptr;
    }
    _dirtyEnabled = on;
    _shadowValid = false;
}

// Push the given rectangles of the sprite buffer to the panel in one
// SPI transaction. The transaction holds the Arduino SPI bus lock (shared
// with LoRa and SD) and endWrite() waits for the bus to go idle before
// releasing it, so no other bus user can interleave with a push.
void Display::pushBands(const Band* bands, int n) {
    _lcd.startWrite();
    for (int i = 0; i < n; i++) {
        const Band& b = bands[i];
        _lcd.setClipRect(b.x0, b.y0, b.x1 - b.x0 + 1, b.y1 - b.y0 + 1);
        _buffer.pushSprite(0, 0);
    }
    _lcd.clearClipRect();
    _lcd.endWrite();
}

void Display::setDmaFlush(bool on) {
    if (on && !_bounce[0]) {
        for (int i = 0; i < 2; i++) {
            _bounce[i] = (uint16_t*)heap_caps_malloc(BOUNCE_PIXELS * 2,
                                                     MALLOC_CAP_DMA | MALLOC_CAP_INTERNAL);
        }
        if (!_bounce[0] || !_bounce[1]) {
            Serial.println("Display: no DMA RAM for flush bounce buffers, DMA flush off");
            on = false;
        }
    }
    if (!on) {
        for (int i = 0; i < 2; i++) {
            if (_bounce[i]) heap_caps_free(_bounce[i]);
            _bounce[i] = nullptr;
        }
    }
    _dmaEnabled = on;
}

// DMA variant of pushBands(). Each band is sent in chunks of whole rows
// copied into alternating bounce buffers. pushImageDMA() starts the
// transfer and returns; the next pushImageDMA() first sets the panel
// window, which spins until the previous transfer has finished, so a
// bounce buffer is never overwritten while it is being sent (chunk i
// is copied only after chunk i-2 has completed).
//
// Bus sharing: everything runs inside one startWrite()/endWrite() pair,
// which holds the Arduino SPI bus lock used by the LoRa radio and SD
// card. Panel_LCD::endWrite() waits for the last DMA transfer to finish
// before releasing the lock, so no other bus user can start mid-transfer.
// The frame is therefore fully on the panel when flush() returns; the
// overlap is between copying chunk N+1 and sending chunk N.
void Display::pushBandsDMA(const Band* bands, int n) {
    const uint16_t* fb = (const uint16_t*)_buffer.getBuffer();
    int which = 0;
    _lcd.startWrite();
    for (int i = 0; i < n; i++) {
        const Band& b = bands[i];
        const int w = b.x1 - b.x0 + 1;
        const int rowsPerChunk = BOUNCE_PIXELS / w;
        for (int y = b.y0; y <= b.y1; y += rowsPerChunk) {
            int rows = b.y1 - y + 1;
            if (rows > rowsPerChunk) rows = rowsPerChunk;
            uint16_t* dst = _bounce[which];
            const uint16_t* src = fb + y * _width + b.x0;
            if (w == _width) {
                memcpy(dst, src, (size_t)rows * w * 2);
            } else {
                for (int r = 0; r < rows; r++) {
                    memcpy(dst + r * w, src + r * _width, w * 2);
                }
            }
            _lcd.pushImageDMA(b.x0, y, w, rows, (const lgfx::swap565_t*)dst);
            which ^= 1;
        }
    }
    _lcd.endWrite();
}

// Frame flush. With dirty flushing on, the sprite is compared row by row
// against _shadow (the last frame sent); each changed row contributes its
// first..last changed pixel span, rows within BAND_MERGE_GAP of each other
// merge into one band, and only those bands are pushed. _shadow is updated
// during the scan, so after every flush it equals the sprite.
//
// A full push happens when the shadow is invalid, when bands cover more
// than 60% of the screen, and every FULL_REFRESH_MS as a safety net in
// case the panel ever gets out of step with the shadow.
void Display::flush() {
    // Panel is asleep (idle stage 3) and shows nothing: skip the SPI push.
    if (_panelAsleep) return;
    const uint32_t t0 = micros();
    const int W = _width, H = _height;
    uint16_t* fb = (uint16_t*)_buffer.getBuffer();

    Band bands[MAX_BANDS];
    int nb = 0;
    bool full = true;
    bool fallback = false;

    if (_dirtyEnabled && _shadow && fb && _shadowValid &&
        millis() - _lastFullMs < FULL_REFRESH_MS) {
        full = false;
        const int words = W / 2;  // compare two pixels at a time
        for (int y = 0; y < H; y++) {
            const uint32_t* a = (const uint32_t*)(fb + y * W);
            uint32_t* s = (uint32_t*)(_shadow + y * W);
            int first = 0;
            while (first < words && a[first] == s[first]) first++;
            if (first == words) continue;
            int last = words - 1;
            while (a[last] == s[last]) last--;
            memcpy(s + first, a + first, (last - first + 1) * 4);
            const int16_t x0 = first * 2, x1 = last * 2 + 1;
            if (nb > 0 && (y - bands[nb - 1].y1 <= BAND_MERGE_GAP || nb == MAX_BANDS)) {
                Band& b = bands[nb - 1];
                b.y1 = y;
                if (x0 < b.x0) b.x0 = x0;
                if (x1 > b.x1) b.x1 = x1;
            } else {
                bands[nb++] = Band{x0, (int16_t)y, x1, (int16_t)y};
            }
        }
        uint32_t area = 0;
        for (int i = 0; i < nb; i++) {
            area += (uint32_t)(bands[i].x1 - bands[i].x0 + 1) * (bands[i].y1 - bands[i].y0 + 1);
        }
        if (area * 10 > (uint32_t)W * H * 6) {
            full = true;
            fallback = true;
        }
    } else if (_dirtyEnabled && _shadow && fb) {
        memcpy(_shadow, fb, (size_t)W * H * 2);
    }

    uint32_t bytes = 0;
    if (full) {
        nb = 1;
        bands[0] = Band{0, 0, (int16_t)(W - 1), (int16_t)(H - 1)};
        if (_dmaEnabled && fb) {
            pushBandsDMA(bands, 1);
        } else {
            _buffer.pushSprite(0, 0);
        }
        _shadowValid = (_shadow != nullptr);
        _lastFullMs = millis();
        bytes = W * H * 2;
    } else if (nb > 0) {
        if (_dmaEnabled) pushBandsDMA(bands, nb);
        else pushBands(bands, nb);
        for (int i = 0; i < nb; i++) {
            bytes += (uint32_t)(bands[i].x1 - bands[i].x0 + 1) * (bands[i].y1 - bands[i].y0 + 1) * 2;
        }
    }

    const uint32_t dt = micros() - t0;
    FlushStats& st = _flushStats;
    st.frames++;
    st.totalUs += dt;
    if (dt > st.maxUs) st.maxUs = dt;
    st.totalBytes += bytes;
    st.totalRects += nb;
    if (full) st.fullPushes++;
    if (fallback) st.fallbacks++;
    if (!full && nb == 0) st.skipped++;

    // Mark that a frame has been flushed (for capture modes)
    if (_textCaptureEnabled || _primitiveCaptureEnabled) {
        _frameFlushed = true;
    }
}

void Display::setBrightness(uint8_t level) {
    // A lit backlight over a sleeping ST7789 shows a black screen (and
    // flush() skips pushes while asleep). Any caller that turns the light
    // on therefore wakes the panel first, so the invariant "backlight on
    // => panel awake" holds no matter which code path set the level.
    if (level > 0 && _panelAsleep) setPanelSleep(false);
    _lcd.setBrightness(level);
}

void Display::setPanelSleep(bool on) {
    if (on == _panelAsleep) return;
    // Backlight off before the panel sleeps, so it is never lit over a
    // sleeping panel (see setBrightness()).
    if (on) _lcd.setBrightness(0);
    _lcd.startWrite();
    if (on) {
        _lcd.writeCommand(0x28);  // DISPOFF
        _lcd.writeCommand(0x10);  // SLPIN
    } else {
        _lcd.writeCommand(0x11);  // SLPOUT
        _lcd.endWrite();
        delay(6);                 // ST7789: 5 ms after SLPOUT before the next command
        _lcd.startWrite();
        _lcd.writeCommand(0x29);  // DISPON
    }
    _lcd.endWrite();
    _panelAsleep = on;
    invalidateFlush();
}

void Display::drawText(int x, int y, const char* text, uint16_t color) {
    if (!text) return;

    // Capture text position if enabled
    if (_textCaptureEnabled && _capturedTextCount < MAX_CAPTURED_TEXTS) {
        CapturedText& ct = _capturedTexts[_capturedTextCount];
        ct.x = x;
        ct.y = y;
        ct.color = color;
        // Copy text, truncating if needed
        size_t len = strlen(text);
        if (len >= sizeof(ct.text)) {
            len = sizeof(ct.text) - 1;
        }
        memcpy(ct.text, text, len);
        ct.text[len] = '\0';
        _capturedTextCount++;
    }

    _buffer.setTextColor(color);
    const size_t n = strlen(text);
    size_t pos = 0;
    while (pos < n) {
        emoji_text::Segment seg = emoji_text::next(text, n, pos, fontHasCb, this);
        if (seg.kind == emoji_text::Kind::Text) {
            x += drawTextRun(x, y, text + seg.start, seg.len, color);
        } else if (seg.kind == emoji_text::Kind::Emoji) {
            drawEmoji(x, y, seg.cp, color);
            x += emojiSize();
        }
        pos += seg.len;
    }
}

// LovyanGFX takes NUL-terminated strings, so text runs are copied into a
// stack buffer in chunks that end on a UTF-8 boundary. textRunWidth and
// drawTextRun chunk identically, which keeps measuring equal to drawing.
static constexpr size_t kTextChunk = 128;

static size_t chunkLen(const char* s, size_t len) {
    if (len < kTextChunk) return len;
    size_t c = kTextChunk - 1;
    while (c > 0 && (static_cast<uint8_t>(s[c]) & 0xC0) == 0x80) c--;
    return c > 0 ? c : kTextChunk - 1;
}

// Synthesised bold draws each glyph twice, 1 px apart, which fills in the
// counters of M, #, w and m when glyphs sit at their normal advance. Bold
// runs are therefore drawn glyph by glyph with 1 px extra spacing, and
// measured the same way.
static size_t utf8Len(const char* s, size_t len) {
    uint8_t b = static_cast<uint8_t>(s[0]);
    size_t n = b < 0x80 ? 1 : (b >> 5) == 0x06 ? 2 : (b >> 4) == 0x0E ? 3 : (b >> 3) == 0x1E ? 4 : 1;
    if (n > len) n = len;
    for (size_t i = 1; i < n; i++) {
        if ((static_cast<uint8_t>(s[i]) & 0xC0) != 0x80) return i;
    }
    return n;
}

int Display::textRunWidth(const char* s, size_t len) {
    char buf[kTextChunk];
    int w = 0;
    if (_fakeBold) {
        while (len > 0) {
            size_t c = utf8Len(s, len);
            memcpy(buf, s, c);
            buf[c] = '\0';
            w += _buffer.textWidth(buf) + 1;
            s += c;
            len -= c;
        }
        return w;
    }
    while (len > 0) {
        size_t c = chunkLen(s, len);
        memcpy(buf, s, c);
        buf[c] = '\0';
        w += _buffer.textWidth(buf);
        s += c;
        len -= c;
    }
    return w;
}

int Display::drawTextRun(int x, int y, const char* s, size_t len, uint16_t color) {
    char buf[kTextChunk];
    int x0 = x;
    if (_fakeBold) {
        while (len > 0) {
            size_t c = utf8Len(s, len);
            memcpy(buf, s, c);
            buf[c] = '\0';
            _buffer.setCursor(x, y);
            _buffer.print(buf);
            _buffer.setCursor(x + 1, y);
            _buffer.print(buf);
            x += _buffer.textWidth(buf) + 1;
            s += c;
            len -= c;
        }
        return x - x0;
    }
    while (len > 0) {
        size_t c = chunkLen(s, len);
        memcpy(buf, s, c);
        buf[c] = '\0';
        _buffer.setCursor(x, y);
        _buffer.print(buf);
        x += _buffer.textWidth(buf);
        s += c;
        len -= c;
    }
    return x - x0;
}

bool Display::fontHasGlyph(uint32_t cp) const {
    // Same rule as lgfx::GFXfont::getGlyph (private): within first..last and,
    // when the font has EncodeRanges, inside one of them.
    if (!_gfxFont || cp > 0xFFFF) return false;
    if (cp < _gfxFont->first || cp > _gfxFont->last) return false;
    if (_gfxFont->range_num == 0) return true;
    for (uint16_t i = 0; i < _gfxFont->range_num; i++) {
        if (cp >= _gfxFont->range[i].start && cp <= _gfxFont->range[i].end) return true;
    }
    return false;
}

bool Display::fontHasCb(uint32_t cp, void* ctx) {
    return static_cast<const Display*>(ctx)->fontHasGlyph(cp);
}

int Display::textRunWidthCb(const char* s, size_t len, void* ctx) {
    return static_cast<Display*>(ctx)->textRunWidth(s, len);
}

// Emoji glyph side for the active font: the table sizes are 12 and 16 px,
// larger fonts use them at 2x so the glyph stays pixel-exact.
static void emojiClass(int fontHeight, int* side, int* mult) {
    if (fontHeight >= 32)      { *side = 16; *mult = 2; }
    else if (fontHeight >= 24) { *side = 12; *mult = 2; }
    else if (fontHeight >= 16) { *side = 16; *mult = 1; }
    else                       { *side = 12; *mult = 1; }
}

int Display::emojiSize() const {
    int side, mult;
    emojiClass(_fontHeight, &side, &mult);
    return side * mult * _emojiScale;
}

void Display::setEmojiScale(int scale) {
    _emojiScale = scale < 1 ? 1 : (scale > 3 ? 3 : scale);
}

int Display::emojiOnlyCount(const char* text) {
    if (!text) return 0;
    return emoji_text::emojiOnlyCount(text, strlen(text), fontHasCb, this);
}

// Draw one emoji cluster with its top-left at (x, y) of a text line: the
// glyph is centred on the font's cell height, so at scale 1 a 12 px glyph
// next to a 10 px font overhangs the cell by 1 px above and below. Scaled
// glyphs (emoji-only bubbles) are top-aligned; the caller sizes the line.
void Display::drawEmoji(int x, int y, uint32_t cp, uint16_t color) {
    int side, mult;
    emojiClass(_fontHeight, &side, &mult);
    const uint8_t* bits;
    if (cp == emoji_text::kFlagCluster) {
        bits = side == 12 ? emoji_glyphs::kFlag12 : emoji_glyphs::kFlag16;
    } else {
        int idx = emoji_glyphs::find(cp);
        if (idx >= 0) {
            bits = side == 12 ? emoji_glyphs::kGlyph12 + idx * emoji_glyphs::kBytes12
                              : emoji_glyphs::kGlyph16 + idx * emoji_glyphs::kBytes16;
        } else {
            bits = side == 12 ? emoji_glyphs::kPlaceholder12 : emoji_glyphs::kPlaceholder16;
        }
    }
    int scale = mult * _emojiScale;
    int px = side * scale;
    int gy = (_emojiScale == 1) ? y + (_fontHeight - px) / 2 : y;
    if (scale == 1) {
        uint8_t rows[16 * 2];
        emoji_text::unpackRows(bits, side, rows);
        drawBitmap1(x, gy, side, side, rows, color);
        return;
    }
    // Scaled: one fillRect per horizontal run of set pixels.
    for (int r = 0; r < side; r++) {
        int c = 0;
        while (c < side) {
            int bit = r * side + c;
            if (!(bits[bit >> 3] & (0x80 >> (bit & 7)))) { c++; continue; }
            int start = c;
            while (c < side) {
                int b2 = r * side + c;
                if (!(bits[b2 >> 3] & (0x80 >> (b2 & 7)))) break;
                c++;
            }
            _buffer.fillRect(x + start * scale, gy + r * scale, (c - start) * scale, scale, color);
        }
    }
}

void Display::drawTextCentered(int y, const char* text, uint16_t color) {
    if (!text) return;
    int tw = textWidth(text);
    int x = (_width - tw) / 2;
    drawText(x, y, text, color);
}

void Display::drawChar(int x, int y, char c, uint16_t color) {
    char str[2] = {c, '\0'};
    drawText(x, y, str, color);
}

int Display::textWidth(const char* text) {
    if (!text) return 0;
    const size_t n = strlen(text);
    int w = emoji_text::measure(text, n, fontHasCb, textRunWidthCb, emojiSize(), this);
    // Bold runs already include 1 px per glyph (see textRunWidth), which
    // covers the second pass's overhang.
    return w;
}

void Display::setFontSize(FontSize size) {
    setFont(size, _fontStyle);
}

void Display::setFontStyle(FontStyle style) {
    setFont(_fontSize, style);
}

// Core font dispatch: resolve (size, style) to either an AA font slot or a
// bitmap mono font, and cache the active metrics. Bitmap mono sizes ignore
// style — Spleen doesn't ship with bold/italic, and synthesising them on
// pixel-native fonts looks broken, so we fall through to the regular slot.
void Display::setFont(FontSize size, FontStyle style) {
    _fontSize = size;
    _fontStyle = style;

    // Bold is synthesised for the proportional word fonts: drawText prints
    // the string twice, 1 px apart. Italic has no bitmap form and renders
    // upright.
    const BitmapFace* face = nullptr;
    switch (size) {
        // Each text step moves a word font one rung up the ladder
        // ark10 -> ark12 -> ark16 -> Spleen 12x24. ark16 keeps its size at
        // step 1 so Large text only grows the smaller fonts; step 2 (Extra
        // large) reaches the 24 px rung from ark12 and ark16.
        case FontSize::TINY_AA:
        case FontSize::NEXT11:
        case FontSize::ARK10: {
            static const BitmapFace* const k[] = { &ARK10, &ARK12, &ARK16 };
            face = k[_textStep]; break;
        }
        case FontSize::SMALL_AA:
        case FontSize::MEDIUM_AA:
        case FontSize::NEXT13:
        case FontSize::ARK12: {
            static const BitmapFace* const k[] = { &ARK12, &ARK16, &SPLEEN24 };
            face = k[_textStep]; break;
        }
        case FontSize::LARGE_AA:
        case FontSize::NEXT17:
        case FontSize::ARK16: {
            static const BitmapFace* const k[] = { &ARK16, &ARK16, &SPLEEN24 };
            face = k[_textStep]; break;
        }
        case FontSize::MONO: {
            static const BitmapFace* const k[] = { &COZETTE, &SPLEEN16, &SPLEEN24 };
            face = k[_textStep]; break;
        }
        default: break;
    }
    if (face) {
        _proportional = (face != &COZETTE && face != &SPLEEN16 && face != &SPLEEN24);
        _fakeBold = _proportional &&
            (style == FontStyle::BOLD || style == FontStyle::BOLD_ITALIC);
        _buffer.setFont(face->font);
        _gfxFont = face->font;
        _fontHeight = face->height;
        // Advance of 'x' as the column step for callers that treat the
        // font as monospace.
        _fontWidth = _buffer.textWidth("x") + (_fakeBold ? 1 : 0);
        return;
    }

    _proportional = false;
    _fakeBold = false;
    int idx = static_cast<int>(size);
    if (idx < 0 || idx > 3) idx = 2;  // Default to MEDIUM
    _fontWidth = FONT_METRICS[idx].width;
    _fontHeight = FONT_METRICS[idx].height;
    _buffer.setFont(FONT_METRICS[idx].font);
    _gfxFont = FONT_METRICS[idx].font;
}

void Display::setTextStep(int step) {
    if (step < 0) step = 0;
    if (step > 2) step = 2;
    if (_textStep == step) return;
    _textStep = step;
    setFont(_fontSize, _fontStyle);
}

const char* Display::getFontSizeName(FontSize size) {
    switch (size) {
        case FontSize::TINY:      return "Tiny";
        case FontSize::SMALL:     return "Small";
        case FontSize::MEDIUM:    return "Medium";
        case FontSize::LARGE:     return "Large";
        case FontSize::TINY_AA:   return "TinyAA";
        case FontSize::SMALL_AA:  return "SmallAA";
        case FontSize::MEDIUM_AA: return "MediumAA";
        case FontSize::LARGE_AA:  return "LargeAA";
        case FontSize::NEXT11:    return "Next11";
        case FontSize::NEXT13:    return "Next13";
        case FontSize::NEXT17:    return "Next17";
        case FontSize::MONO:      return "Mono";
        case FontSize::ARK10:     return "Ark10";
        case FontSize::ARK12:     return "Ark12";
        case FontSize::ARK16:     return "Ark16";
        default: return "Unknown";
    }
}

void Display::drawBoxChar(int x, int y, char boxChar, uint16_t color) {
    // Render box-drawing characters as custom graphics
    int cx = x + _fontWidth / 2;   // Center X
    int cy = y + _fontHeight / 2;  // Center Y

    switch (boxChar) {
        case BoxChars::HORIZONTAL:  // ─
            _buffer.drawFastHLine(x, cy, _fontWidth, color);
            break;

        case BoxChars::VERTICAL:  // │
            _buffer.drawFastVLine(cx, y, _fontHeight, color);
            break;

        case BoxChars::TOP_LEFT:  // ┌
            _buffer.drawFastHLine(cx, cy, _fontWidth - _fontWidth/2, color);
            _buffer.drawFastVLine(cx, cy, _fontHeight - _fontHeight/2, color);
            break;

        case BoxChars::TOP_RIGHT:  // ┐
            _buffer.drawFastHLine(x, cy, _fontWidth/2 + 1, color);
            _buffer.drawFastVLine(cx, cy, _fontHeight - _fontHeight/2, color);
            break;

        case BoxChars::BOTTOM_LEFT:  // └
            _buffer.drawFastHLine(cx, cy, _fontWidth - _fontWidth/2, color);
            _buffer.drawFastVLine(cx, y, _fontHeight/2 + 1, color);
            break;

        case BoxChars::BOTTOM_RIGHT:  // ┘
            _buffer.drawFastHLine(x, cy, _fontWidth/2 + 1, color);
            _buffer.drawFastVLine(cx, y, _fontHeight/2 + 1, color);
            break;

        case BoxChars::T_LEFT:  // ├
            _buffer.drawFastVLine(cx, y, _fontHeight, color);
            _buffer.drawFastHLine(cx, cy, _fontWidth - _fontWidth/2, color);
            break;

        case BoxChars::T_RIGHT:  // ┤
            _buffer.drawFastVLine(cx, y, _fontHeight, color);
            _buffer.drawFastHLine(x, cy, _fontWidth/2 + 1, color);
            break;

        case BoxChars::T_TOP:  // ┬
            _buffer.drawFastHLine(x, cy, _fontWidth, color);
            _buffer.drawFastVLine(cx, cy, _fontHeight - _fontHeight/2, color);
            break;

        case BoxChars::T_BOTTOM:  // ┴
            _buffer.drawFastHLine(x, cy, _fontWidth, color);
            _buffer.drawFastVLine(cx, y, _fontHeight/2 + 1, color);
            break;

        case BoxChars::CROSS:  // ┼
            _buffer.drawFastHLine(x, cy, _fontWidth, color);
            _buffer.drawFastVLine(cx, y, _fontHeight, color);
            break;
    }
}

void Display::drawBox(int x, int y, int w, int h, const char* title,
                      uint16_t borderColor, uint16_t titleColor) {
    // w and h are in character cells
    int px = x * _fontWidth;
    int py = y * _fontHeight;
    int pw = w * _fontWidth;
    int ph = h * _fontHeight;

    // Draw corners
    drawBoxChar(px, py, BoxChars::TOP_LEFT, borderColor);
    drawBoxChar(px + pw - _fontWidth, py, BoxChars::TOP_RIGHT, borderColor);
    drawBoxChar(px, py + ph - _fontHeight, BoxChars::BOTTOM_LEFT, borderColor);
    drawBoxChar(px + pw - _fontWidth, py + ph - _fontHeight, BoxChars::BOTTOM_RIGHT, borderColor);

    // Draw horizontal edges
    for (int i = 1; i < w - 1; i++) {
        drawBoxChar(px + i * _fontWidth, py, BoxChars::HORIZONTAL, borderColor);
        drawBoxChar(px + i * _fontWidth, py + ph - _fontHeight, BoxChars::HORIZONTAL, borderColor);
    }

    // Draw vertical edges
    for (int i = 1; i < h - 1; i++) {
        drawBoxChar(px, py + i * _fontHeight, BoxChars::VERTICAL, borderColor);
        drawBoxChar(px + pw - _fontWidth, py + i * _fontHeight, BoxChars::VERTICAL, borderColor);
    }

    // Draw title if provided
    if (title && strlen(title) > 0) {
        int titleLen = strlen(title);
        int titleStart = 2;  // Characters from left edge

        // Draw title with surrounding dashes
        drawBoxChar(px + _fontWidth, py, BoxChars::HORIZONTAL, borderColor);
        drawText(px + titleStart * _fontWidth, py, " ", borderColor);
        drawText(px + (titleStart + 1) * _fontWidth, py, title, titleColor);
        drawText(px + (titleStart + 1 + titleLen) * _fontWidth, py, " ", borderColor);
    }
}

void Display::drawHLine(int x, int y, int w, bool leftConnect, bool rightConnect,
                        uint16_t color) {
    int px = x * _fontWidth;
    int py = y * _fontHeight;

    // Left end
    if (leftConnect) {
        drawBoxChar(px, py, BoxChars::T_LEFT, color);
    } else {
        drawBoxChar(px, py, BoxChars::HORIZONTAL, color);
    }

    // Middle
    for (int i = 1; i < w - 1; i++) {
        drawBoxChar(px + i * _fontWidth, py, BoxChars::HORIZONTAL, color);
    }

    // Right end
    if (rightConnect) {
        drawBoxChar(px + (w - 1) * _fontWidth, py, BoxChars::T_RIGHT, color);
    } else {
        drawBoxChar(px + (w - 1) * _fontWidth, py, BoxChars::HORIZONTAL, color);
    }
}

void Display::drawList(int x, int y, int w, const char** items, int count, int selected,
                       uint16_t textColor, uint16_t selectBg, uint16_t selectFg) {
    for (int i = 0; i < count; i++) {
        int px = x * _fontWidth;
        int py = (y + i) * _fontHeight;
        int pw = w * _fontWidth;

        if (i == selected) {
            // Draw selection background
            _buffer.fillRect(px, py, pw, _fontHeight, selectBg);

            // Draw selection indicator and text
            drawText(px, py, ">", selectFg);
            drawText(px + _fontWidth * 2, py, items[i], selectFg);
        } else {
            // Draw normal item
            drawText(px + _fontWidth * 2, py, items[i], textColor);
        }
    }
}

void Display::drawProgressBar(int x, int y, int w, int h, float progress,
                              uint16_t fgColor, uint16_t bgColor) {
    // Clamp progress to 0-1 range
    if (progress < 0.0f) progress = 0.0f;
    if (progress > 1.0f) progress = 1.0f;

    // Draw background
    _buffer.fillRect(x, y, w, h, bgColor);

    // Draw filled portion
    int fillWidth = static_cast<int>(w * progress);
    if (fillWidth > 0) {
        _buffer.fillRect(x, y, fillWidth, h, fgColor);
    }
}

void Display::drawBattery(int x, int y, uint8_t percent) {
    // Graphical pill-shaped battery with three vertical fill segments.
    // Footprint: 20×10 px (18 body + 2 nub).
    if (percent > 100) percent = 100;

    const int bodyW = 18;
    const int bodyH = 10;
    const uint16_t frame = Colors::LIGHT_GRAY;

    _buffer.drawRect(x, y, bodyW, bodyH, frame);
    _buffer.fillRect(x + bodyW, y + 3, 2, 4, frame);

    uint16_t fill;
    if (percent <= 15)      fill = Colors::RED;
    else if (percent <= 35) fill = Colors::YELLOW;
    else                    fill = Colors::GREEN;

    int filled;
    if      (percent > 66) filled = 3;
    else if (percent > 33) filled = 2;
    else if (percent > 5)  filled = 1;
    else                   filled = 0;

    const int segW = 4;
    const int segH = 6;
    for (int i = 0; i < filled; i++) {
        int sx = x + 2 + i * (segW + 1);
        _buffer.fillRect(sx, y + 2, segW, segH, fill);
    }
}

void Display::drawSignal(int x, int y, int bars) {
    // Signal indicator: ascending bars pattern
    // 4 bars maximum, increasing height

    int barWidth = 3;
    int spacing = 1;
    int maxHeight = 12;

    for (int i = 0; i < 4; i++) {
        int barHeight = (maxHeight * (i + 1)) / 4;
        int bx = x + i * (barWidth + spacing);
        int by = y + (maxHeight - barHeight);

        uint16_t color = (i < bars) ? Colors::GREEN : Colors::DARK_GRAY;
        _buffer.fillRect(bx, by, barWidth, barHeight, color);
    }
}

// Internal helper: three ascending bars (widths 3, heights 3/6/9).
// Footprint: 11×10 px — bars occupy the bottom 9 rows.
static void drawThreeBars(LGFX_Sprite& buf, int x, int y, int bars,
                          uint16_t fg, uint16_t dim) {
    const int barW = 3;
    const int gap = 1;
    for (int i = 0; i < 3; i++) {
        int bh = 3 + i * 3;                // 3, 6, 9
        int bx = x + i * (barW + gap);
        int by = y + 1 + (9 - bh);
        uint16_t c = (i < bars) ? fg : dim;
        buf.fillRect(bx, by, barW, bh, c);
    }
}

void Display::drawWifi(int x, int y, int bars) {
    if (bars < 0) bars = 0;
    if (bars > 3) bars = 3;
    drawThreeBars(_buffer, x, y, bars, Colors::CYAN, Colors::DARK_GRAY);
}

void Display::drawGps(int x, int y, int bars) {
    if (bars < 0) bars = 0;
    if (bars > 3) bars = 3;
    // Small dot above the bars marks this as "GPS" vs "WiFi" even when
    // colors are not obvious at small sizes.
    uint16_t accent = Colors::ORANGE;
    uint16_t dim = Colors::DARK_GRAY;
    _buffer.fillRect(x + 4, y - 1, 2, 2, (bars > 0) ? accent : dim);
    drawThreeBars(_buffer, x, y, bars, accent, dim);
}

void Display::drawBitmap1(int x, int y, int w, int h, const uint8_t* data, uint16_t color) {
    _buffer.drawBitmap(x, y, data, w, h, color);
}

void Display::drawPixel(int x, int y, uint16_t color) {
    if (_primitiveCaptureEnabled && _capturedPrimitiveCount < MAX_CAPTURED_PRIMITIVES) {
        CapturedPrimitive& cp = _capturedPrimitives[_capturedPrimitiveCount++];
        cp.type = PrimitiveType::DRAW_PIXEL;
        cp.color = color;
        cp.pixel.x = x;
        cp.pixel.y = y;
    }
    _buffer.drawPixel(x, y, color);
}

void Display::fillRect(int x, int y, int w, int h, uint16_t color) {
    if (_primitiveCaptureEnabled && _capturedPrimitiveCount < MAX_CAPTURED_PRIMITIVES) {
        CapturedPrimitive& cp = _capturedPrimitives[_capturedPrimitiveCount++];
        cp.type = PrimitiveType::FILL_RECT;
        cp.color = color;
        cp.rect.x = x;
        cp.rect.y = y;
        cp.rect.w = w;
        cp.rect.h = h;
    }
    _buffer.fillRect(x, y, w, h, color);
}

void Display::drawRect(int x, int y, int w, int h, uint16_t color) {
    if (_primitiveCaptureEnabled && _capturedPrimitiveCount < MAX_CAPTURED_PRIMITIVES) {
        CapturedPrimitive& cp = _capturedPrimitives[_capturedPrimitiveCount++];
        cp.type = PrimitiveType::DRAW_RECT;
        cp.color = color;
        cp.rect.x = x;
        cp.rect.y = y;
        cp.rect.w = w;
        cp.rect.h = h;
    }
    _buffer.drawRect(x, y, w, h, color);
}

void Display::fillRectAlpha(int x, int y, int w, int h, uint16_t color, uint8_t alpha) {
    if (alpha == 0) return;
    if (alpha == 255) { fillRect(x, y, w, h, color); return; }
    uint16_t* buf = (uint16_t*)_buffer.getBuffer();
    if (!buf) return;
    const int bw = _buffer.width(), bh = _buffer.height();
    int x0 = x < 0 ? 0 : x, y0 = y < 0 ? 0 : y;
    int x1 = x + w > bw ? bw : x + w, y1 = y + h > bh ? bh : y + h;
    if (x0 >= x1 || y0 >= y1) return;
    // Pre-multiply the source; the sprite stores byte-swapped RGB565.
    const uint32_t ia = 255 - alpha;
    const uint32_t sr = ((color >> 11) & 0x1F) * alpha;
    const uint32_t sg = ((color >> 5) & 0x3F) * alpha;
    const uint32_t sb = (color & 0x1F) * alpha;
    for (int py = y0; py < y1; py++) {
        uint16_t* row = buf + py * bw;
        for (int px = x0; px < x1; px++) {
            uint16_t d = row[px];
            d = (uint16_t)((d >> 8) | (d << 8));
            // Round to nearest: truncating drops the 5-bit red/blue
            // channels to 0 before the 6-bit green, which tints dark
            // surfaces green under a black dim.
            uint32_t r = (sr + ((d >> 11) & 0x1F) * ia + 127) / 255;
            uint32_t g = (sg + ((d >> 5) & 0x3F) * ia + 127) / 255;
            uint32_t b = (sb + (d & 0x1F) * ia + 127) / 255;
            uint16_t o = (uint16_t)((r << 11) | (g << 5) | b);
            row[px] = (uint16_t)((o >> 8) | (o << 8));
        }
    }
}

void Display::fillRectDithered(int x, int y, int w, int h, uint16_t color, int density) {
    // Clamp density to 0-100
    if (density <= 0) return;
    if (density >= 100) {
        fillRect(x, y, w, h, color);
        return;
    }

    // For 50% density, use simple checkerboard - skip by 2 instead of per-pixel modulo
    if (density == 50) {
        for (int py = 0; py < h; py++) {
            int startPx = (py & 1);  // Alternate starting offset each row
            for (int px = startPx; px < w; px += 2) {
                _buffer.drawPixel(x + px, y + py, color);
            }
        }
    }
    // For 25% density, draw every other pixel on every other row
    else if (density == 25) {
        for (int py = 0; py < h; py += 2) {
            for (int px = 0; px < w; px += 2) {
                _buffer.drawPixel(x + px, y + py, color);
            }
        }
    }
    // For 75% density, draw all except every other pixel on every other row
    else if (density == 75) {
        for (int py = 0; py < h; py++) {
            if (py & 1) {
                // Odd rows: draw all pixels
                _buffer.drawFastHLine(x, y + py, w, color);
            } else {
                // Even rows: draw all except at even x positions (skip 0, 2, 4...)
                // Draw odd positions
                for (int px = 1; px < w; px += 2) {
                    _buffer.drawPixel(x + px, y + py, color);
                }
            }
        }
    }
    // For other densities, use ordered dithering with 4x4 Bayer matrix
    else {
        // 4x4 Bayer matrix thresholds pre-scaled (multiply by 6.25 = 100/16)
        // Using fixed-point: threshold * 100 / 16 = threshold * 25 / 4
        static const uint8_t bayerThreshold[4][4] = {
            {  0, 50, 12, 62 },   // 0*6.25, 8*6.25, 2*6.25, 10*6.25
            { 75, 25, 87, 37 },   // 12*6.25, 4*6.25, 14*6.25, 6*6.25
            { 18, 68,  6, 56 },   // 3*6.25, 11*6.25, 1*6.25, 9*6.25
            { 93, 43, 81, 31 }    // 15*6.25, 7*6.25, 13*6.25, 5*6.25
        };

        for (int py = 0; py < h; py++) {
            const uint8_t* rowThreshold = bayerThreshold[py & 3];
            for (int px = 0; px < w; px++) {
                if (density > rowThreshold[px & 3]) {
                    _buffer.drawPixel(x + px, y + py, color);
                }
            }
        }
    }
}

void Display::fillRectHLines(int x, int y, int w, int h, uint16_t color, int spacing) {
    // Fill with horizontal lines at given spacing
    // spacing=2 means every other line (50%), spacing=3 means every 3rd line (33%), etc.
    if (spacing <= 0) spacing = 1;
    if (spacing == 1) {
        fillRect(x, y, w, h, color);
        return;
    }

    for (int py = 0; py < h; py++) {
        if (py % spacing == 0) {
            _buffer.drawFastHLine(x, y + py, w, color);
        }
    }
}

void Display::fillRectVLines(int x, int y, int w, int h, uint16_t color, int spacing) {
    // Fill with vertical lines at given spacing
    // spacing=2 means every other line (50%), spacing=3 means every 3rd line (33%), etc.
    if (spacing <= 0) spacing = 1;
    if (spacing == 1) {
        fillRect(x, y, w, h, color);
        return;
    }

    for (int px = 0; px < w; px++) {
        if (px % spacing == 0) {
            _buffer.drawFastVLine(x + px, y, h, color);
        }
    }
}

void Display::drawBitmap(int x, int y, int w, int h, const uint16_t* data) {
    if (!data) return;
    if (_primitiveCaptureEnabled && _capturedPrimitiveCount < MAX_CAPTURED_PRIMITIVES) {
        CapturedPrimitive& cp = _capturedPrimitives[_capturedPrimitiveCount++];
        cp.type = PrimitiveType::DRAW_BITMAP;
        cp.color = 0;  // No transparency
        cp.rect.x = x;
        cp.rect.y = y;
        cp.rect.w = w;
        cp.rect.h = h;
    }
    _buffer.pushImage(x, y, w, h, data);
}

void Display::drawBitmapTransparent(int x, int y, int w, int h, const uint16_t* data, uint16_t transparentColor) {
    if (!data) return;
    if (_primitiveCaptureEnabled && _capturedPrimitiveCount < MAX_CAPTURED_PRIMITIVES) {
        CapturedPrimitive& cp = _capturedPrimitives[_capturedPrimitiveCount++];
        cp.type = PrimitiveType::DRAW_BITMAP_TRANSPARENT;
        cp.color = transparentColor;
        cp.rect.x = x;
        cp.rect.y = y;
        cp.rect.w = w;
        cp.rect.h = h;
    }
    // Draw pixel by pixel, skipping transparent pixels
    for (int py = 0; py < h; py++) {
        for (int px = 0; px < w; px++) {
            uint16_t color = data[py * w + px];
            if (color != transparentColor) {
                _buffer.drawPixel(x + px, y + py, color);
            }
        }
    }
}

void Display::drawLine(int x1, int y1, int x2, int y2, uint16_t color) {
    if (_primitiveCaptureEnabled && _capturedPrimitiveCount < MAX_CAPTURED_PRIMITIVES) {
        CapturedPrimitive& cp = _capturedPrimitives[_capturedPrimitiveCount++];
        cp.type = PrimitiveType::DRAW_LINE;
        cp.color = color;
        cp.line.x1 = x1;
        cp.line.y1 = y1;
        cp.line.x2 = x2;
        cp.line.y2 = y2;
    }
    _buffer.drawLine(x1, y1, x2, y2, color);
}

void Display::drawCircle(int x, int y, int r, uint16_t color) {
    if (_primitiveCaptureEnabled && _capturedPrimitiveCount < MAX_CAPTURED_PRIMITIVES) {
        CapturedPrimitive& cp = _capturedPrimitives[_capturedPrimitiveCount++];
        cp.type = PrimitiveType::DRAW_CIRCLE;
        cp.color = color;
        cp.circle.x = x;
        cp.circle.y = y;
        cp.circle.r = r;
    }
    _buffer.drawCircle(x, y, r, color);
}

void Display::fillCircle(int x, int y, int r, uint16_t color) {
    if (_primitiveCaptureEnabled && _capturedPrimitiveCount < MAX_CAPTURED_PRIMITIVES) {
        CapturedPrimitive& cp = _capturedPrimitives[_capturedPrimitiveCount++];
        cp.type = PrimitiveType::FILL_CIRCLE;
        cp.color = color;
        cp.circle.x = x;
        cp.circle.y = y;
        cp.circle.r = r;
    }
    _buffer.fillCircle(x, y, r, color);
}

void Display::drawTriangle(int x1, int y1, int x2, int y2, int x3, int y3, uint16_t color) {
    if (_primitiveCaptureEnabled && _capturedPrimitiveCount < MAX_CAPTURED_PRIMITIVES) {
        CapturedPrimitive& cp = _capturedPrimitives[_capturedPrimitiveCount++];
        cp.type = PrimitiveType::DRAW_TRIANGLE;
        cp.color = color;
        cp.triangle.x1 = x1;
        cp.triangle.y1 = y1;
        cp.triangle.x2 = x2;
        cp.triangle.y2 = y2;
        cp.triangle.x3 = x3;
        cp.triangle.y3 = y3;
    }
    _buffer.drawTriangle(x1, y1, x2, y2, x3, y3, color);
}

void Display::fillTriangle(int x1, int y1, int x2, int y2, int x3, int y3, uint16_t color) {
    if (_primitiveCaptureEnabled && _capturedPrimitiveCount < MAX_CAPTURED_PRIMITIVES) {
        CapturedPrimitive& cp = _capturedPrimitives[_capturedPrimitiveCount++];
        cp.type = PrimitiveType::FILL_TRIANGLE;
        cp.color = color;
        cp.triangle.x1 = x1;
        cp.triangle.y1 = y1;
        cp.triangle.x2 = x2;
        cp.triangle.y2 = y2;
        cp.triangle.x3 = x3;
        cp.triangle.y3 = y3;
    }
    _buffer.fillTriangle(x1, y1, x2, y2, x3, y3, color);
}

void Display::drawRoundRect(int x, int y, int w, int h, int r, uint16_t color) {
    if (_primitiveCaptureEnabled && _capturedPrimitiveCount < MAX_CAPTURED_PRIMITIVES) {
        CapturedPrimitive& cp = _capturedPrimitives[_capturedPrimitiveCount++];
        cp.type = PrimitiveType::DRAW_ROUND_RECT;
        cp.color = color;
        cp.roundRect.x = x;
        cp.roundRect.y = y;
        cp.roundRect.w = w;
        cp.roundRect.h = h;
        cp.roundRect.r = r;
    }
    _buffer.drawRoundRect(x, y, w, h, r, color);
}

void Display::fillRoundRect(int x, int y, int w, int h, int r, uint16_t color) {
    if (_primitiveCaptureEnabled && _capturedPrimitiveCount < MAX_CAPTURED_PRIMITIVES) {
        CapturedPrimitive& cp = _capturedPrimitives[_capturedPrimitiveCount++];
        cp.type = PrimitiveType::FILL_ROUND_RECT;
        cp.color = color;
        cp.roundRect.x = x;
        cp.roundRect.y = y;
        cp.roundRect.w = w;
        cp.roundRect.h = h;
        cp.roundRect.r = r;
    }
    _buffer.fillRoundRect(x, y, w, h, r, color);
}

bool Display::saveScreenshot(const char* path) {
    if (!_initialized) {
        Serial.println("[Screenshot] Display not initialized");
        return false;
    }

    // Initialize SD if needed. Lock around the entire screenshot write
    // so a Core 0 worker remount can't tear FATFS out from under us.
    if (!SDManager::ensureMounted()) {
        Serial.println("[Screenshot] SD card not available");
        return false;
    }
    SDManager::ScopedLock lk;

    // Create screenshots directory if it doesn't exist
    if (!SD.exists("/screenshots")) {
        SD.mkdir("/screenshots");
    }

    File file = SDManager::openWithRetry(&SD, path, FILE_WRITE);
    if (!file) {
        Serial.printf("[Screenshot] Cannot create file: %s\n", path);
        return false;
    }

    const int width = _width;
    const int height = _height;

    // BMP file uses 24-bit color (3 bytes per pixel) with 4-byte row alignment
    int rowSize = ((width * 3 + 3) / 4) * 4;  // Row size padded to 4-byte boundary
    int imageSize = rowSize * height;
    int fileSize = 54 + imageSize;  // 14 (file header) + 40 (DIB header) + pixels

    // BMP File Header (14 bytes)
    uint8_t bmpFileHeader[14] = {
        'B', 'M',                                           // Signature
        (uint8_t)(fileSize), (uint8_t)(fileSize >> 8),     // File size (bytes 2-5)
        (uint8_t)(fileSize >> 16), (uint8_t)(fileSize >> 24),
        0, 0, 0, 0,                                         // Reserved
        54, 0, 0, 0                                         // Pixel data offset (54 bytes)
    };
    file.write(bmpFileHeader, 14);

    // DIB Header (BITMAPINFOHEADER - 40 bytes)
    uint8_t bmpInfoHeader[40] = {
        40, 0, 0, 0,                                        // Header size
        (uint8_t)(width), (uint8_t)(width >> 8),           // Width
        (uint8_t)(width >> 16), (uint8_t)(width >> 24),
        (uint8_t)(height), (uint8_t)(height >> 8),         // Height
        (uint8_t)(height >> 16), (uint8_t)(height >> 24),
        1, 0,                                               // Color planes
        24, 0,                                              // Bits per pixel (24-bit)
        0, 0, 0, 0,                                         // Compression (BI_RGB)
        (uint8_t)(imageSize), (uint8_t)(imageSize >> 8),   // Image size
        (uint8_t)(imageSize >> 16), (uint8_t)(imageSize >> 24),
        0x13, 0x0B, 0, 0,                                   // X pixels per meter (2835)
        0x13, 0x0B, 0, 0,                                   // Y pixels per meter (2835)
        0, 0, 0, 0,                                         // Colors in palette
        0, 0, 0, 0                                          // Important colors
    };
    file.write(bmpInfoHeader, 40);

    // Get pointer to sprite buffer (RGB565 format)
    uint16_t* buffer = (uint16_t*)_buffer.getBuffer();
    if (!buffer) {
        Serial.println("[Screenshot] Cannot access display buffer");
        file.close();
        return false;
    }

    // Allocate row buffer for 24-bit conversion
    uint8_t* rowBuffer = (uint8_t*)malloc(rowSize);
    if (!rowBuffer) {
        Serial.println("[Screenshot] Out of memory for row buffer");
        file.close();
        return false;
    }

    // Write pixel data (BMP stores rows bottom-to-top)
    for (int y = height - 1; y >= 0; y--) {
        // Convert row from RGB565 to BGR24 (BMP uses BGR order)
        for (int x = 0; x < width; x++) {
            uint16_t pixel = buffer[y * width + x];

            // Extract RGB565 components and expand to 8-bit
            uint8_t r = ((pixel >> 11) & 0x1F) << 3;  // 5 bits -> 8 bits
            uint8_t g = ((pixel >> 5) & 0x3F) << 2;   // 6 bits -> 8 bits
            uint8_t b = (pixel & 0x1F) << 3;          // 5 bits -> 8 bits

            // Fill in the missing bits for better color accuracy
            r |= r >> 5;
            g |= g >> 6;
            b |= b >> 5;

            // BMP uses BGR order
            rowBuffer[x * 3] = b;
            rowBuffer[x * 3 + 1] = g;
            rowBuffer[x * 3 + 2] = r;
        }

        // Pad remaining bytes in row to 0
        for (int x = width * 3; x < rowSize; x++) {
            rowBuffer[x] = 0;
        }

        file.write(rowBuffer, rowSize);
    }

    free(rowBuffer);
    file.close();

    Serial.printf("[Screenshot] Saved: %s (%d bytes)\n", path, fileSize);
    return true;
}

size_t Display::getScreenshotRLE(uint8_t* buffer, size_t maxSize) {
    if (!_initialized || !buffer) {
        return 0;
    }

    // Get pointer to sprite buffer (RGB565 format)
    uint16_t* fb = (uint16_t*)_buffer.getBuffer();
    if (!fb) {
        return 0;
    }

    const int totalPixels = _width * _height;
    size_t pos = 0;

    uint16_t prev = fb[0];
    uint8_t count = 1;

    for (int i = 1; i < totalPixels; i++) {
        uint16_t curr = fb[i];
        if (curr == prev && count < 255) {
            count++;
        } else {
            // Write run: [count:1][color_lo:1][color_hi:1]
            if (pos + 3 > maxSize) {
                return 0;  // Buffer overflow
            }
            buffer[pos++] = count;
            buffer[pos++] = prev & 0xFF;
            buffer[pos++] = (prev >> 8) & 0xFF;
            prev = curr;
            count = 1;
        }
    }

    // Write final run
    if (pos + 3 > maxSize) {
        return 0;
    }
    buffer[pos++] = count;
    buffer[pos++] = prev & 0xFF;
    buffer[pos++] = (prev >> 8) & 0xFF;

    return pos;
}

void Display::setTextCaptureEnabled(bool enabled) {
    _textCaptureEnabled = enabled;
    if (enabled) {
        clearCapturedText();
        _frameFlushed = false;
    }
}

void Display::clearCapturedText() {
    _capturedTextCount = 0;
}

size_t Display::getCapturedTextJSON(char* buffer, size_t maxSize) {
    if (!buffer || maxSize < 3) {
        return 0;
    }

    size_t pos = 0;
    buffer[pos++] = '[';

    for (size_t i = 0; i < _capturedTextCount && pos < maxSize - 50; i++) {
        const CapturedText& ct = _capturedTexts[i];

        if (i > 0) {
            buffer[pos++] = ',';
        }

        // Escape special characters in text for JSON
        char escapedText[128];
        size_t ej = 0;
        for (size_t j = 0; ct.text[j] && ej < sizeof(escapedText) - 2; j++) {
            char c = ct.text[j];
            if (c == '"' || c == '\\') {
                escapedText[ej++] = '\\';
            } else if (c == '\n') {
                escapedText[ej++] = '\\';
                c = 'n';
            } else if (c == '\r') {
                escapedText[ej++] = '\\';
                c = 'r';
            } else if (c == '\t') {
                escapedText[ej++] = '\\';
                c = 't';
            }
            escapedText[ej++] = c;
        }
        escapedText[ej] = '\0';

        int written = snprintf(buffer + pos, maxSize - pos,
            "{\"x\":%d,\"y\":%d,\"color\":%u,\"text\":\"%s\"}",
            ct.x, ct.y, ct.color, escapedText);

        if (written < 0 || (size_t)written >= maxSize - pos) {
            break;
        }
        pos += written;
    }

    if (pos < maxSize - 1) {
        buffer[pos++] = ']';
    }
    buffer[pos] = '\0';

    return pos;
}

void Display::setPrimitiveCaptureEnabled(bool enabled) {
    _primitiveCaptureEnabled = enabled;
    if (enabled) {
        clearCapturedPrimitives();
        _frameFlushed = false;
    }
}

void Display::clearCapturedPrimitives() {
    _capturedPrimitiveCount = 0;
}

size_t Display::getCapturedPrimitivesJSON(char* buffer, size_t maxSize) {
    if (!buffer || maxSize < 3) {
        return 0;
    }

    // Primitive type names for JSON output
    static const char* typeNames[] = {
        "fill_rect", "draw_rect", "draw_line",
        "fill_circle", "draw_circle",
        "fill_triangle", "draw_triangle",
        "fill_round_rect", "draw_round_rect",
        "draw_pixel", "draw_bitmap", "draw_bitmap_transparent"
    };

    size_t pos = 0;
    buffer[pos++] = '[';

    for (size_t i = 0; i < _capturedPrimitiveCount && pos < maxSize - 150; i++) {
        const CapturedPrimitive& cp = _capturedPrimitives[i];

        if (i > 0) {
            buffer[pos++] = ',';
        }

        int written = 0;
        const char* typeName = typeNames[(int)cp.type];

        switch (cp.type) {
            case PrimitiveType::FILL_RECT:
            case PrimitiveType::DRAW_RECT:
                written = snprintf(buffer + pos, maxSize - pos,
                    "{\"type\":\"%s\",\"x\":%d,\"y\":%d,\"w\":%d,\"h\":%d,\"color\":%u}",
                    typeName, cp.rect.x, cp.rect.y, cp.rect.w, cp.rect.h, cp.color);
                break;

            case PrimitiveType::DRAW_LINE:
                written = snprintf(buffer + pos, maxSize - pos,
                    "{\"type\":\"%s\",\"x1\":%d,\"y1\":%d,\"x2\":%d,\"y2\":%d,\"color\":%u}",
                    typeName, cp.line.x1, cp.line.y1, cp.line.x2, cp.line.y2, cp.color);
                break;

            case PrimitiveType::FILL_CIRCLE:
            case PrimitiveType::DRAW_CIRCLE:
                written = snprintf(buffer + pos, maxSize - pos,
                    "{\"type\":\"%s\",\"x\":%d,\"y\":%d,\"r\":%d,\"color\":%u}",
                    typeName, cp.circle.x, cp.circle.y, cp.circle.r, cp.color);
                break;

            case PrimitiveType::FILL_TRIANGLE:
            case PrimitiveType::DRAW_TRIANGLE:
                written = snprintf(buffer + pos, maxSize - pos,
                    "{\"type\":\"%s\",\"x1\":%d,\"y1\":%d,\"x2\":%d,\"y2\":%d,\"x3\":%d,\"y3\":%d,\"color\":%u}",
                    typeName, cp.triangle.x1, cp.triangle.y1, cp.triangle.x2, cp.triangle.y2,
                    cp.triangle.x3, cp.triangle.y3, cp.color);
                break;

            case PrimitiveType::FILL_ROUND_RECT:
            case PrimitiveType::DRAW_ROUND_RECT:
                written = snprintf(buffer + pos, maxSize - pos,
                    "{\"type\":\"%s\",\"x\":%d,\"y\":%d,\"w\":%d,\"h\":%d,\"r\":%d,\"color\":%u}",
                    typeName, cp.roundRect.x, cp.roundRect.y, cp.roundRect.w, cp.roundRect.h,
                    cp.roundRect.r, cp.color);
                break;

            case PrimitiveType::DRAW_PIXEL:
                written = snprintf(buffer + pos, maxSize - pos,
                    "{\"type\":\"%s\",\"x\":%d,\"y\":%d,\"color\":%u}",
                    typeName, cp.pixel.x, cp.pixel.y, cp.color);
                break;

            case PrimitiveType::DRAW_BITMAP:
            case PrimitiveType::DRAW_BITMAP_TRANSPARENT:
                written = snprintf(buffer + pos, maxSize - pos,
                    "{\"type\":\"%s\",\"x\":%d,\"y\":%d,\"w\":%d,\"h\":%d,\"transparent_color\":%u}",
                    typeName, cp.rect.x, cp.rect.y, cp.rect.w, cp.rect.h, cp.color);
                break;
        }

        if (written < 0 || (size_t)written >= maxSize - pos) {
            break;
        }
        pos += written;
    }

    if (pos < maxSize - 1) {
        buffer[pos++] = ']';
    }
    buffer[pos] = '\0';

    return pos;
}

// Sprite support methods
Sprite* Display::createSprite(int width, int height) {
    Sprite* sprite = new Sprite(this);
    if (!sprite->create(width, height)) {
        delete sprite;
        return nullptr;
    }
    return sprite;
}

void Display::destroySprite(Sprite* sprite) {
    if (sprite) {
        delete sprite;
    }
}

const lgfx::GFXfont* Display::getCurrentFont() const {
    int idx = static_cast<int>(_fontSize);
    if (idx < 0 || idx > 3) idx = 2;
    return FONT_METRICS[idx].font;
}

// Sprite class implementation
Sprite::Sprite(Display* parent) : _parent(parent), _sprite(&parent->getBuffer()) {
}

Sprite::~Sprite() {
    destroy();
}

bool Sprite::create(int width, int height) {
    if (_valid) {
        destroy();
    }

    _width = width;
    _height = height;
    _sprite.setColorDepth(16);
    // Prefer PSRAM. Internal heap is often under 64 KB on this board,
    // so a 320×240 sprite (150 KB) is guaranteed to fail without this.
    _sprite.setPsram(true);

    void* buffer = _sprite.createSprite(width, height);
    if (!buffer) {
        Serial.printf("Sprite: Failed to create %dx%d sprite\n", width, height);
        return false;
    }

    _valid = true;
    _sprite.fillSprite(0x0000);
    return true;
}

void Sprite::destroy() {
    if (_valid) {
        _sprite.deleteSprite();
        _valid = false;
        _width = 0;
        _height = 0;
    }
}

void Sprite::clear(uint16_t color) {
    if (_valid) {
        _sprite.fillSprite(color);
    }
}

void Sprite::drawPixel(int x, int y, uint16_t color) {
    if (_valid) {
        _sprite.drawPixel(x, y, color);
    }
}

void Sprite::fillRect(int x, int y, int w, int h, uint16_t color) {
    if (_valid) {
        _sprite.fillRect(x, y, w, h, color);
    }
}

void Sprite::drawRect(int x, int y, int w, int h, uint16_t color) {
    if (_valid) {
        _sprite.drawRect(x, y, w, h, color);
    }
}

void Sprite::drawLine(int x1, int y1, int x2, int y2, uint16_t color) {
    if (_valid) {
        _sprite.drawLine(x1, y1, x2, y2, color);
    }
}

void Sprite::drawCircle(int x, int y, int r, uint16_t color) {
    if (_valid) {
        _sprite.drawCircle(x, y, r, color);
    }
}

void Sprite::fillCircle(int x, int y, int r, uint16_t color) {
    if (_valid) {
        _sprite.fillCircle(x, y, r, color);
    }
}

void Sprite::drawTriangle(int x1, int y1, int x2, int y2, int x3, int y3, uint16_t color) {
    if (_valid) {
        _sprite.drawTriangle(x1, y1, x2, y2, x3, y3, color);
    }
}

void Sprite::fillTriangle(int x1, int y1, int x2, int y2, int x3, int y3, uint16_t color) {
    if (_valid) {
        _sprite.fillTriangle(x1, y1, x2, y2, x3, y3, color);
    }
}

void Sprite::drawRoundRect(int x, int y, int w, int h, int r, uint16_t color) {
    if (_valid) {
        _sprite.drawRoundRect(x, y, w, h, r, color);
    }
}

void Sprite::fillRoundRect(int x, int y, int w, int h, int r, uint16_t color) {
    if (_valid) {
        _sprite.fillRoundRect(x, y, w, h, r, color);
    }
}

void Sprite::drawText(int x, int y, const char* text, uint16_t color) {
    if (_valid && _parent && text) {
        _sprite.setFont(_parent->getCurrentFont());
        _sprite.setTextColor(color);
        _sprite.setCursor(x, y + _parent->getFontHeight());
        _sprite.print(text);
    }
}

bool Sprite::drawJpeg(const uint8_t* data, size_t len,
                      int x, int y, int max_w, int max_h,
                      int off_x, int off_y, float scale_x, float scale_y) {
    if (!_valid) return false;
    return _sprite.drawJpg(data, len, x, y, max_w, max_h,
                           off_x, off_y, scale_x, scale_y);
}

bool Sprite::drawPng(const uint8_t* data, size_t len,
                     int x, int y, int max_w, int max_h,
                     int off_x, int off_y, float scale_x, float scale_y) {
    if (!_valid) return false;
    return _sprite.drawPng(data, len, x, y, max_w, max_h,
                           off_x, off_y, scale_x, scale_y);
}

const uint8_t* Sprite::rawBuffer() const {
    if (!_valid) return nullptr;
    return (const uint8_t*)const_cast<LGFX_Sprite&>(_sprite).getBuffer();
}

// Helper to swap bytes in RGB565 value (for buffer format conversion)
static inline uint16_t swap565(uint16_t color) {
    return (color >> 8) | (color << 8);
}

void Sprite::push(int x, int y, uint8_t alpha) {
    if (!_valid || !_parent) return;

    LGFX_Sprite& dest = _parent->getBuffer();

    if (alpha >= 255) {
        // Full opacity - use hardware push with proper transparency handling
        if (_hasTransparent) {
            _sprite.pushSprite(&dest, x, y, _transparentColor);
        } else {
            _sprite.pushSprite(&dest, x, y);
        }
    } else if (alpha > 0) {
        // Software alpha blending with direct buffer access
        uint16_t* srcBuf = (uint16_t*)_sprite.getBuffer();
        uint16_t* dstBuf = (uint16_t*)dest.getBuffer();
        if (!srcBuf || !dstBuf) return;

        int dstW = dest.width();
        int dstH = dest.height();
        int srcW = _width;
        int srcH = _height;

        // LGFX stores RGB565 in big-endian (byte-swapped) format in the buffer
        // We need to swap bytes when reading and writing for correct color handling
        uint16_t transColorSwapped = swap565(_transparentColor);

        // Pre-calculate inverse alpha
        uint16_t invAlpha = 255 - alpha;

        // Blend each pixel
        for (int sy = 0; sy < srcH; sy++) {
            int dy = y + sy;
            if (dy < 0 || dy >= dstH) continue;

            uint16_t* srcRow = srcBuf + sy * srcW;
            uint16_t* dstRow = dstBuf + dy * dstW;

            for (int sx = 0; sx < srcW; sx++) {
                int dx = x + sx;
                if (dx < 0 || dx >= dstW) continue;

                uint16_t srcRaw = srcRow[sx];

                // Skip transparent pixels (compare in buffer format)
                if (_hasTransparent && srcRaw == transColorSwapped) continue;

                // Swap bytes to get standard RGB565 format for blending
                uint16_t srcColor = swap565(srcRaw);
                uint16_t dstColor = swap565(dstRow[dx]);

                // Extract RGB565 components
                uint8_t srcR = (srcColor >> 11) & 0x1F;
                uint8_t srcG = (srcColor >> 5) & 0x3F;
                uint8_t srcB = srcColor & 0x1F;

                uint8_t dstR = (dstColor >> 11) & 0x1F;
                uint8_t dstG = (dstColor >> 5) & 0x3F;
                uint8_t dstB = dstColor & 0x1F;

                // Blend: result = src * alpha + dst * (255 - alpha)
                uint8_t outR = (srcR * alpha + dstR * invAlpha) / 255;
                uint8_t outG = (srcG * alpha + dstG * invAlpha) / 255;
                uint8_t outB = (srcB * alpha + dstB * invAlpha) / 255;

                // Pack back to RGB565 and swap bytes for buffer format
                uint16_t outColor = (outR << 11) | (outG << 5) | outB;
                dstRow[dx] = swap565(outColor);
            }
        }
    }
    // alpha == 0: fully transparent, do nothing
}
