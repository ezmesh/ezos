-- Host test: util.charset emoji handling (display / map_non_emoji /
-- boundaries), util.chat_ascii keeping emoji, and ezui.text never
-- splitting an emoji cluster when wrapping or truncating.
package.path = 'lua/?.lua;' .. package.path

local GLYPHS = { [0x1F44D] = true, [0x2764] = true, [0x1F600] = true, [0x1F468] = true, [0x1F602] = true }
-- Fake display: ASCII 5 px, each emoji cluster 12 px (keeps measuring
-- cluster-aware like the C++ side).
_G.ez = { display = {} }
ez.display.has_emoji = function(cp) return GLYPHS[cp] == true end

local charset = require('util.charset')

-- Without glyphs (no binding) display() equals ascii().
local saved = ez.display.has_emoji
ez.display.has_emoji = nil
assert(charset.display('a \xF0\x9F\x91\x8D') == 'a ?')
ez.display.has_emoji = saved

local THUMB = '\xF0\x9F\x91\x8D'
local TONE = '\xF0\x9F\x8F\xBD'
local HEART_VS = '\xE2\x9D\xA4\xEF\xB8\x8F'
local FAMILY = '\xF0\x9F\x91\xA8\xE2\x80\x8D\xF0\x9F\x91\xA9\xE2\x80\x8D\xF0\x9F\x91\xA7'
local NL_FLAG = '\xF0\x9F\x87\xB3\xF0\x9F\x87\xB1'
local NOGLYPH = '\xF0\x9F\xAB\xB8'   -- U+1FAF8, not in GLYPHS but in an emoji block
local CJK = '\xE4\xB8\xAD'            -- U+4E2D, not an emoji

-- Drawable clusters survive whole (skin tone, VS16, ZWJ joins, flags).
assert(charset.display('ok ' .. THUMB .. TONE .. '!') == 'ok ' .. THUMB .. TONE .. '!')
assert(charset.display(HEART_VS) == HEART_VS)
assert(charset.display(FAMILY) == FAMILY)
assert(charset.display(NL_FLAG) == NL_FLAG)
-- Emoji block without a glyph: kept, the renderer draws a placeholder.
assert(charset.display('x' .. NOGLYPH .. 'y') == 'x' .. NOGLYPH .. 'y')
-- Not an emoji: one '?', like any other unsupported character.
assert(charset.display('x' .. CJK .. 'y') == 'x?y')
-- Typographic mapping still applies around emoji.
assert(charset.display('a \xE2\x80\x94 ' .. THUMB) == 'a -- ' .. THUMB)
-- Stray modifiers are dropped (keycap 1 FE0F 20E3 -> "1").
assert(charset.display('1\xEF\xB8\x8F\xE2\x83\xA3') == '1')
-- Broken sequences are never kept.
assert(charset.display('\xF0\x9F\x91') == '???')

-- Boundaries: a cluster is one step for cursor keys / Backspace.
local s = 'a' .. THUMB .. TONE .. 'b'
assert(charset.next_boundary(s, 1) == 2)
assert(charset.next_boundary(s, 2) == 2 + #THUMB + #TONE)
assert(charset.prev_boundary(s, #s) == #s - 1)
assert(charset.prev_boundary(s, #s - 1) == 1)
assert(charset.prev_boundary(s, 1) == 0)
assert(charset.prev_boundary('', 0) == 0)

-- chat_ascii is charset.display: same mapping, one '?' per character.
local chat_ascii = require('util.chat_ascii')
assert(chat_ascii.text('hi ' .. THUMB .. ' \xE2\x86\x92') == 'hi ' .. THUMB .. ' ->')
assert(chat_ascii.text('\xE2\x80\x9Cq\xE2\x80\x9D ' .. HEART_VS) == '"q" ' .. HEART_VS)

-- ezui.text: wrapping and truncation step over whole clusters.
ez.display.text_width = function(str)
    local w, i = 0, 1
    while i <= #str do
        local j = charset.next_boundary(str, i)
        w = w + ((j - i > 1) and 12 or 5)
        i = j
    end
    return w
end
local text = require('ezui.text')
local word = string.rep(THUMB .. TONE, 6)          -- 72 px, no spaces
local lines = text.wrap(word, 30)
for _, l in ipairs(lines) do
    assert(#l % (#THUMB + #TONE) == 0, 'wrap split an emoji cluster')
end
assert(table.concat(lines) == word)
local t = text.truncate('abc' .. THUMB .. THUMB .. THUMB, 40)
assert(t == 'abc' .. THUMB .. '..', t)

print('emoji charset tests passed')
