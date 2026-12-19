#pragma once

#include <cstdint>
#include <LovyanGFX.hpp>

#include "aa_font_core.h"

// Anti-aliased bitmap font runtime: glyph lookup and measuring live in
// aa_font_core.h; this adds drawing onto an LGFX sprite.
namespace aa_font {

// Draw UTF-8 `text` with its top-left at (x, y_top). Codepoints the font
// has no glyph for are skipped.
void drawText(LGFX_Sprite& buf, int x, int y_top, const char* text,
              uint16_t color, const Font& f);

}  // namespace aa_font
