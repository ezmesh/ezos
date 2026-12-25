#pragma once

#include <cstdint>
#include <LovyanGFX.hpp>
#include "../config.h"
#include "backlight_light.h"

// Default SPI write clock for the ST7789, in MHz. Overridden at boot by
// the NVS pref `disp_spi_mhz` (namespace lua_storage). The ESP32-S3 SPI
// clock is APB (80 MHz) divided by an integer, so only 80, 40, 26.67,
// 20, ... MHz are reachable; LovyanGFX rounds any request down to the
// next reachable value (60 -> 40).
// Default for dirty-region flushing (pref `disp_dirty`, "0"/"1").
#ifndef EZ_DISP_DIRTY
#define EZ_DISP_DIRTY 0
#endif

// Default for DMA flushing through internal-RAM bounce buffers
// (pref `disp_dma`, "0"/"1").
#ifndef EZ_DISP_DMA
#define EZ_DISP_DMA 0
#endif

#ifndef EZ_DISP_SPI_MHZ
#define EZ_DISP_SPI_MHZ 80
#endif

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

// Color definitions (RGB565)
namespace Colors {
    constexpr uint16_t BLACK       = 0x0000;
    constexpr uint16_t WHITE       = 0xFFFF;
    constexpr uint16_t GREEN       = 0x07E0;
    constexpr uint16_t DARK_GREEN  = 0x03E0;
    constexpr uint16_t CYAN        = 0x07FF;
    constexpr uint16_t RED         = 0xF800;
    constexpr uint16_t YELLOW      = 0xFFE0;
    constexpr uint16_t ORANGE      = 0xFD20;
    constexpr uint16_t BLUE        = 0x001F;
    constexpr uint16_t GRAY        = 0x8410;
    constexpr uint16_t DARK_GRAY   = 0x4208;
    constexpr uint16_t LIGHT_GRAY  = 0xC618;

    // TUI theme colors
    constexpr uint16_t BACKGROUND  = BLACK;
    constexpr uint16_t FOREGROUND  = GREEN;
    constexpr uint16_t HIGHLIGHT   = CYAN;
    constexpr uint16_t BORDER      = DARK_GREEN;
    constexpr uint16_t TEXT        = GREEN;
    constexpr uint16_t TEXT_DIM    = DARK_GREEN;
    constexpr uint16_t SELECTION   = 0x0320;    // Dark cyan background
    constexpr uint16_t ERROR       = RED;
    constexpr uint16_t WARNING     = YELLOW;
    constexpr uint16_t SUCCESS     = GREEN;
}

// Forward declaration
class Display;

// Sprite class for off-screen rendering with alpha support
class Sprite {
public:
    Sprite(Display* parent);
    ~Sprite();

    // Prevent copying
    Sprite(const Sprite&) = delete;
    Sprite& operator=(const Sprite&) = delete;

    // Creation/destruction
    bool create(int width, int height);
    void destroy();
    bool isValid() const { return _valid; }

    // Properties
    int width() const { return _width; }
    int height() const { return _height; }
    void setTransparentColor(uint16_t color) { _transparentColor = color; _hasTransparent = true; }
    void clearTransparentColor() { _hasTransparent = false; }

    // Drawing operations (mirror Display API)
    void clear(uint16_t color = 0x0000);
    void drawPixel(int x, int y, uint16_t color);
    void fillRect(int x, int y, int w, int h, uint16_t color);
    void drawRect(int x, int y, int w, int h, uint16_t color);
    void drawLine(int x1, int y1, int x2, int y2, uint16_t color);
    void drawCircle(int x, int y, int r, uint16_t color);
    void fillCircle(int x, int y, int r, uint16_t color);
    void drawTriangle(int x1, int y1, int x2, int y2, int x3, int y3, uint16_t color);
    void fillTriangle(int x1, int y1, int x2, int y2, int x3, int y3, uint16_t color);
    void drawRoundRect(int x, int y, int w, int h, int r, uint16_t color);
    void fillRoundRect(int x, int y, int w, int h, int r, uint16_t color);
    void drawText(int x, int y, const char* text, uint16_t color);

    // Image decode into the sprite's pixel buffer. Lets callers decode
    // a JPEG/PNG once at create time and then reuse the rasterised
    // sprite for fast blits every frame.
    bool drawJpeg(const uint8_t* data, size_t len,
                  int x, int y,
                  int max_w, int max_h,
                  int off_x, int off_y,
                  float scale_x, float scale_y);
    bool drawPng(const uint8_t* data, size_t len,
                 int x, int y,
                 int max_w, int max_h,
                 int off_x, int off_y,
                 float scale_x, float scale_y);

    // Return a pointer to the sprite's raw pixel buffer. Bytes are
    // laid out as width*height big-endian RGB565 (LGFX buffer format),
    // which is exactly what ez.display.draw_bitmap expects, so the
    // bytes can be cached to disk and blitted straight back to the
    // framebuffer with no per-pixel conversion. Returns nullptr if
    // the sprite was never successfully created.
    const uint8_t* rawBuffer() const;
    size_t rawBufferSize() const { return _valid ? (size_t)_width * _height * 2 : 0; }

    // Composite to parent display buffer
    // alpha: 0 = fully transparent, 255 = fully opaque
    void push(int x, int y, uint8_t alpha = 255);

private:
    Display* _parent;
    LGFX_Sprite _sprite;
    int _width = 0;
    int _height = 0;
    bool _valid = false;
    uint16_t _transparentColor = 0x0000;
    bool _hasTransparent = false;
};

// Font size options. Bare names are Spleen bitmap monospace; values 0-3
// index directly into FONT_METRICS (see display.cpp). Every other size is
// a 1-bit proportional or mono face chosen in Display::setFont, which also
// applies the Large text table. The "_AA" and "NEXT" names are legacy
// aliases from the antialiased packs and now resolve to Ark Pixel.
enum class FontSize : uint8_t {
    TINY      = 0,   // Spleen 6x12   - pixel-native mono
    SMALL     = 1,   // Spleen 8x16   - pixel-native mono
    MEDIUM    = 2,   // Spleen 12x24  - pixel-native mono
    LARGE     = 3,   // Spleen 16x32  - pixel-native mono
    TINY_AA   = 4,   // alias: Ark 10
    SMALL_AA  = 5,   // alias: Ark 12
    MEDIUM_AA = 6,   // alias: Ark 12
    LARGE_AA  = 7,   // alias: Ark 16
    NEXT11    = 8,   // alias: Ark 10
    NEXT13    = 9,   // alias: Ark 12
    NEXT17    = 10,  // alias: Ark 16
    MONO      = 11,  // Cozette 6x13 (Spleen 8x16 in Large text)
    ARK10     = 12,  // Ark Pixel 10px proportional (secondary text)
    ARK12     = 13,  // Ark Pixel 12px proportional (labels, body, titles)
    ARK16     = 14,  // Ark Pixel 16px proportional (large text, dialogs)
};

// Style axis. Bold is synthesised for the Ark word fonts by drawing the
// string twice, 1 px apart; italic and medium render as regular. The
// Spleen and Cozette mono faces ignore style.
enum class FontStyle : uint8_t {
    REGULAR     = 0,
    BOLD        = 1,
    ITALIC      = 2,
    BOLD_ITALIC = 3,
    MEDIUM      = 4,
};

// Font metrics for each size
struct FontMetrics {
    int width;
    int height;
    const lgfx::GFXfont* font;
};

// Box-drawing character mappings for TUI rendering
// These are rendered as custom graphics since most fonts don't include them
namespace BoxChars {
    constexpr char TOP_LEFT     = 0x01;  // ┌
    constexpr char TOP_RIGHT    = 0x02;  // ┐
    constexpr char BOTTOM_LEFT  = 0x03;  // └
    constexpr char BOTTOM_RIGHT = 0x04;  // ┘
    constexpr char HORIZONTAL   = 0x05;  // ─
    constexpr char VERTICAL     = 0x06;  // │
    constexpr char T_LEFT       = 0x07;  // ├
    constexpr char T_RIGHT      = 0x08;  // ┤
    constexpr char T_TOP        = 0x09;  // ┬
    constexpr char T_BOTTOM     = 0x0A;  // ┴
    constexpr char CROSS        = 0x0B;  // ┼
}

class Display {
public:
    Display();
    ~Display() = default;

    // Prevent copying
    Display(const Display&) = delete;
    Display& operator=(const Display&) = delete;

    // Initialization
    bool init();

    // Basic operations
    void clear();
    void flush();
    void setBrightness(uint8_t level);  // 0-255
    // Panel sleep: DISPOFF + SLPIN (on) or SLPOUT + DISPON (off). The
    // ST7789 keeps its frame memory while asleep.
    void setPanelSleep(bool on);
    bool panelAsleep() const { return _panelAsleep; }

    // SPI write clock: the MHz value requested (pref/build flag) and the
    // clock actually produced by the APB/n divider.
    uint32_t spiRequestedMhz() const { return _spiRequestedMhz; }
    uint32_t spiEffectiveHz() const { return _spiEffectiveHz; }

    // Flush statistics since the last reset (ez.display.flush_stats).
    struct FlushStats {
        uint32_t frames;
        uint64_t totalUs;
        uint32_t maxUs;
        uint64_t totalBytes;
        uint32_t totalRects;
        uint32_t fullPushes;    // frames pushed whole (any reason)
        uint32_t fallbacks;     // full pushes because the dirty area was too big
        uint32_t skipped;       // frames with no changed pixels
    };
    const FlushStats& flushStats() const { return _flushStats; }
    void resetFlushStats() { _flushStats = FlushStats{}; }

    // Dirty-region flushing: on, off, and forcing the next flush to push
    // the whole frame (call after anything writes to the panel without
    // going through the sprite buffer).
    bool dirtyFlushEnabled() const { return _dirtyEnabled; }
    void setDirtyFlush(bool on);
    void invalidateFlush() { _shadowValid = false; }
    bool _panelAsleep = false;

    // DMA flushing: rows are copied from the PSRAM sprite into two
    // internal DMA-capable bounce buffers; while one is on the wire the
    // CPU fills the other.
    bool dmaFlushEnabled() const { return _dmaEnabled; }
    void setDmaFlush(bool on);

    // Text rendering
    void drawText(int x, int y, const char* text, uint16_t color = Colors::TEXT);
    void drawTextCentered(int y, const char* text, uint16_t color = Colors::TEXT);
    void drawChar(int x, int y, char c, uint16_t color = Colors::TEXT);

    // Box drawing for TUI elements
    void drawBox(int x, int y, int w, int h, const char* title = nullptr,
                 uint16_t borderColor = Colors::BORDER,
                 uint16_t titleColor = Colors::HIGHLIGHT);

    // Draw a horizontal line with optional left/right connectors
    void drawHLine(int x, int y, int w, bool leftConnect = false, bool rightConnect = false,
                   uint16_t color = Colors::BORDER);

    // List rendering with selection highlight
    void drawList(int x, int y, int w, const char** items, int count, int selected,
                  uint16_t textColor = Colors::TEXT,
                  uint16_t selectBg = Colors::SELECTION,
                  uint16_t selectFg = Colors::HIGHLIGHT);

    // Progress/status bar
    void drawProgressBar(int x, int y, int w, int h, float progress,
                         uint16_t fgColor = Colors::GREEN,
                         uint16_t bgColor = Colors::DARK_GRAY);

    // Battery indicator
    void drawBattery(int x, int y, uint8_t percent);

    // Radio signal indicator
    void drawSignal(int x, int y, int bars);  // 0-4 bars

    // WiFi signal indicator: three ascending bars (0-3 lit) in cyan.
    void drawWifi(int x, int y, int bars);

    // GPS fix indicator: three ascending bars (0-3 lit) in orange, with a
    // small dot above the bars to distinguish it from wifi.
    void drawGps(int x, int y, int bars);

    // Pixel-level access (for custom graphics)
    void drawPixel(int x, int y, uint16_t color);
    void fillRect(int x, int y, int w, int h, uint16_t color);
    void drawRect(int x, int y, int w, int h, uint16_t color);

    // Dithered fill for simulating transparency (checkerboard pattern)
    // density: 0-100, percentage of pixels filled (50 = checkerboard)
    void fillRectDithered(int x, int y, int w, int h, uint16_t color, int density = 50);
    // Blend a solid colour over the sprite: out = color*alpha + dst*(255-alpha).
    void fillRectAlpha(int x, int y, int w, int h, uint16_t color, uint8_t alpha);

    // Line pattern fills for simulating transparency
    // spacing: 2 = every other line (50%), 3 = every 3rd line (33%), etc.
    void fillRectHLines(int x, int y, int w, int h, uint16_t color, int spacing = 2);
    void fillRectVLines(int x, int y, int w, int h, uint16_t color, int spacing = 2);

    // Line drawing
    void drawLine(int x1, int y1, int x2, int y2, uint16_t color);

    // Circle drawing
    void drawCircle(int x, int y, int r, uint16_t color);
    void fillCircle(int x, int y, int r, uint16_t color);

    // Triangle drawing
    void drawTriangle(int x1, int y1, int x2, int y2, int x3, int y3, uint16_t color);
    void fillTriangle(int x1, int y1, int x2, int y2, int x3, int y3, uint16_t color);

    // Rounded rectangle drawing
    void drawRoundRect(int x, int y, int w, int h, int r, uint16_t color);
    void fillRoundRect(int x, int y, int w, int h, int r, uint16_t color);

    // Bitmap drawing (RGB565 format)
    void drawBitmap(int x, int y, int w, int h, const uint16_t* data);
    // 1-bit MSB-first bitmap, rows padded to whole bytes; set bits in
    // `color`, clear bits untouched. One LovyanGFX blit, no blending.
    void drawBitmap1(int x, int y, int w, int h, const uint8_t* data, uint16_t color);
    void drawBitmapTransparent(int x, int y, int w, int h, const uint16_t* data, uint16_t transparentColor);

    // Dimensions
    int getWidth() const { return TFT_WIDTH; }
    int getHeight() const { return TFT_HEIGHT; }
    int getCols() const { return TFT_WIDTH / _fontWidth; }
    int getRows() const { return TFT_HEIGHT / _fontHeight; }
    int getFontWidth() const { return _fontWidth; }
    int getFontHeight() const { return _fontHeight; }

    // Font configuration
    void setFontSize(FontSize size);
    void setFontStyle(FontStyle style);
    void setFont(FontSize size, FontStyle style);
    FontSize getFontSize() const { return _fontSize; }
    FontStyle getFontStyle() const { return _fontStyle; }
    static const char* getFontSizeName(FontSize size);
    // Switch the word/mono font table between Normal and Large text.
    void setTextStep(int step);
    int textStep() const { return _textStep; }

    // Text measurement (UTF-8 aware). Emoji count as emojiSize() each, the
    // same advance drawText uses, so measuring always matches drawing.
    int textWidth(const char* text);

    // Emoji drawn inline by drawText (segmentation in src/util/emoji_text.h,
    // glyphs from tools/gen_emoji.py). The glyph is square: 12 px next to the
    // 10..13 px fonts, 16 px next to 16 px fonts, 12 px at 2x (24) next to
    // 24 px fonts, then multiplied by the emoji scale.
    int emojiSize() const;
    // Integer emoji scale 1..3 (emoji-only chat messages). Text glyphs are
    // not scaled. Callers set it around one draw/measure and reset it to 1.
    void setEmojiScale(int scale);
    int emojiScale() const { return _emojiScale; }
    // Number of emoji when `text` holds only emoji and whitespace, else 0.
    int emojiOnlyCount(const char* text);
    // Does the active text font draw `cp` itself (font glyphs win over emoji)?
    bool fontHasGlyph(uint32_t cp) const;

    // Screenshot capture (saves current buffer to BMP file)
    bool saveScreenshot(const char* path);

    // Get RLE-compressed screenshot data for serial transfer
    // Returns size written to buffer, 0 on error
    // Format: [count:1][color_lo:1][color_hi:1] repeated
    size_t getScreenshotRLE(uint8_t* buffer, size_t maxSize);

    // Text capture for remote control
    // Enable/disable capturing text positions during rendering
    void setTextCaptureEnabled(bool enabled);
    bool isTextCaptureEnabled() const { return _textCaptureEnabled; }

    // Clear captured text (call before rendering a frame)
    void clearCapturedText();

    // Check if a frame has been flushed since capture was enabled
    bool hasFrameBeenFlushed() const { return _frameFlushed; }
    void resetFrameFlushed() { _frameFlushed = false; }

    // Get captured text as JSON array
    // Format: [{"x":0,"y":0,"text":"hello","color":65535}, ...]
    size_t getCapturedTextJSON(char* buffer, size_t maxSize);

private:
    static int readLuaPrefInt(const char* key, int def);
    LGFX _lcd;
    LGFX_Sprite _buffer;
    bool _initialized = false;

    // Current font settings
    FontSize _fontSize = FontSize::MEDIUM;
    FontStyle _fontStyle = FontStyle::REGULAR;
    int _fontWidth = 8;
    int _fontHeight = 16;
    // Proportional word font active (Ark Pixel); bold is then drawn twice.
    bool _proportional = false;
    bool _fakeBold = false;
    // Display > Text size = Large: word fonts one step up, Spleen 8x16 mono.
    int _textStep = 0;
    // Active GFX font, for fontHasGlyph(); emoji scale for setEmojiScale().
    const lgfx::GFXfont* _gfxFont = nullptr;
    int _emojiScale = 1;

    static bool fontHasCb(uint32_t cp, void* ctx);
    static int textRunWidthCb(const char* s, size_t len, void* ctx);
    void drawEmoji(int x, int y, uint32_t cp, uint16_t color);
    int textRunWidth(const char* s, size_t len);
    int drawTextRun(int x, int y, const char* s, size_t len, uint16_t color);

    void drawBoxChar(int x, int y, char boxChar, uint16_t color);

    // Text capture data structure
    struct CapturedText {
        int16_t x;
        int16_t y;
        uint16_t color;
        char text[64];  // Truncated to fit
    };

    // Primitive types for capture
    enum class PrimitiveType : uint8_t {
        FILL_RECT = 0,
        DRAW_RECT = 1,
        DRAW_LINE = 2,
        FILL_CIRCLE = 3,
        DRAW_CIRCLE = 4,
        FILL_TRIANGLE = 5,
        DRAW_TRIANGLE = 6,
        FILL_ROUND_RECT = 7,
        DRAW_ROUND_RECT = 8,
        DRAW_PIXEL = 9,
        DRAW_BITMAP = 10,
        DRAW_BITMAP_TRANSPARENT = 11,
    };

    // Primitive capture data structure (union for different shapes)
    struct CapturedPrimitive {
        PrimitiveType type;
        uint16_t color;  // For bitmap types, this is transparentColor (or 0 for non-transparent)
        union {
            struct { int16_t x, y, w, h; } rect;                    // FILL_RECT, DRAW_RECT, DRAW_BITMAP*
            struct { int16_t x1, y1, x2, y2; } line;                // DRAW_LINE
            struct { int16_t x, y, r; } circle;                     // FILL_CIRCLE, DRAW_CIRCLE
            struct { int16_t x1, y1, x2, y2, x3, y3; } triangle;    // FILL_TRIANGLE, DRAW_TRIANGLE
            struct { int16_t x, y, w, h, r; } roundRect;            // FILL_ROUND_RECT, DRAW_ROUND_RECT
            struct { int16_t x, y; } pixel;                         // DRAW_PIXEL
        };
    };

    // Dirty-region flush state. _shadow holds the frame as last sent to
    // the panel (PSRAM, allocated when dirty flushing is turned on).
    struct Band { int16_t x0, y0, x1, y1; };  // inclusive bounds
    static constexpr int MAX_BANDS = 16;
    static constexpr int BAND_MERGE_GAP = 8;        // rows
    static constexpr uint32_t FULL_REFRESH_MS = 10000;
    bool _dirtyEnabled = false;
    bool _shadowValid = false;
    uint16_t* _shadow = nullptr;
    uint32_t _lastFullMs = 0;
    FlushStats _flushStats = {};
    void pushBands(const Band* bands, int n);
    void pushBandsDMA(const Band* bands, int n);
    static constexpr int BOUNCE_PIXELS = TFT_WIDTH * 6;  // 3840 bytes each
    bool _dmaEnabled = false;
    uint16_t* _bounce[2] = {nullptr, nullptr};

    uint32_t _spiRequestedMhz = EZ_DISP_SPI_MHZ;
    uint32_t _spiEffectiveHz = 0;

    // Text capture state
    bool _textCaptureEnabled = false;
    bool _frameFlushed = false;
    static constexpr size_t MAX_CAPTURED_TEXTS = 128;
    CapturedText _capturedTexts[MAX_CAPTURED_TEXTS];
    size_t _capturedTextCount = 0;

    // Primitive capture state
    bool _primitiveCaptureEnabled = false;
    static constexpr size_t MAX_CAPTURED_PRIMITIVES = 512;
    CapturedPrimitive _capturedPrimitives[MAX_CAPTURED_PRIMITIVES];
    size_t _capturedPrimitiveCount = 0;

public:
    // Primitive capture for remote control
    void setPrimitiveCaptureEnabled(bool enabled);
    bool isPrimitiveCaptureEnabled() const { return _primitiveCaptureEnabled; }
    void clearCapturedPrimitives();
    size_t getCapturedPrimitivesJSON(char* buffer, size_t maxSize);

    // Sprite support
    Sprite* createSprite(int width, int height);
    void destroySprite(Sprite* sprite);

    // Access to internal buffer (for Sprite compositing)
    LGFX_Sprite& getBuffer() { return _buffer; }
    const lgfx::GFXfont* getCurrentFont() const;
};
