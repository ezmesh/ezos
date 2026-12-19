-- Character policy for text drawn with the on-device AA bitmap fonts.
--
-- The fonts cover printable ASCII, the Latin-1 Supplement (U+00A0..U+00FF
-- minus the soft hyphen), en/em dash, curly quotes, bullet, ellipsis, the
-- euro sign and the four arrows (see tools/gen_aa_font.py). Strings that
-- come from peers (contact names, channel messages, node names) go through
-- sanitize() before they are stored or drawn. src/util/font_charset.h
-- implements the same policy in C++; tools/tests/charset.lua and
-- tools/tests/test_font_charset.cpp check that both agree.

local M = {}

local byte, char, sub = string.byte, string.char, string.sub

-- Decode one UTF-8 sequence starting at byte index i.
-- Returns codepoint, next_index. On malformed input (stray continuation
-- byte, truncated or overlong sequence, surrogate, > U+10FFFF) returns
-- nil, i + 1 so the caller resynchronises on the next byte.
function M.decode(s, i)
    local b0 = byte(s, i)
    if b0 < 0x80 then return b0, i + 1 end

    local need, cp, min_cp
    if b0 >= 0xC2 and b0 <= 0xDF then need, cp, min_cp = 1, b0 & 0x1F, 0x80
    elseif b0 >= 0xE0 and b0 <= 0xEF then need, cp, min_cp = 2, b0 & 0x0F, 0x800
    elseif b0 >= 0xF0 and b0 <= 0xF4 then need, cp, min_cp = 3, b0 & 0x07, 0x10000
    else return nil, i + 1 end

    if i + need > #s then return nil, i + 1 end
    for k = 1, need do
        local b = byte(s, i + k)
        if (b & 0xC0) ~= 0x80 then return nil, i + 1 end
        cp = (cp << 6) | (b & 0x3F)
    end
    if cp < min_cp or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF) then
        return nil, i + 1
    end
    return cp, i + need + 1
end

-- True when the AA fonts have a glyph for codepoint cp.
function M.is_covered(cp)
    if cp >= 0x20 and cp <= 0x7E then return true end
    if cp >= 0xA0 and cp <= 0xFF then return cp ~= 0xAD end
    return cp == 0x2013 or cp == 0x2014
        or cp == 0x2018 or cp == 0x2019 or cp == 0x201C or cp == 0x201D
        or cp == 0x2022 or cp == 0x2026 or cp == 0x20AC
        or (cp >= 0x2190 and cp <= 0x2193)
end

-- Codepoints that have no visible glyph and are dropped instead of being
-- replaced by '?': C0/C1 controls, DEL, soft hyphen, zero-width and bidi
-- control characters, BOM.
function M.is_stripped(cp)
    if cp < 0x20 or (cp >= 0x7F and cp <= 0x9F) then return true end
    if cp == 0xAD or cp == 0xFEFF or cp == 0x2060 then return true end
    return (cp >= 0x200B and cp <= 0x200F)
        or (cp >= 0x202A and cp <= 0x202E)
        or (cp >= 0x2066 and cp <= 0x2069)
end

-- Reduce s to what the fonts can draw: covered characters are kept,
-- control characters and invalid UTF-8 are dropped, anything else becomes a
-- single '?'. opts.keep_whitespace keeps '\t' and '\n' (for multi-line text
-- the caller wraps itself). Non-strings are returned unchanged.
function M.sanitize(s, opts)
    if type(s) ~= "string" then return s end
    local keep_ws = opts and opts.keep_whitespace
    -- Fast path: the common all-printable-ASCII case needs no decoding.
    if not s:find(keep_ws and "[^\32-\126\t\n]" or "[^\32-\126]") then
        return s
    end

    local out, n, i, len = {}, 0, 1, #s
    while i <= len do
        local start = i
        local cp
        cp, i = M.decode(s, i)
        if cp then
            if keep_ws and (cp == 9 or cp == 10) then
                n = n + 1; out[n] = char(cp)
            elseif M.is_stripped(cp) then
                -- dropped
            elseif M.is_covered(cp) then
                n = n + 1; out[n] = sub(s, start, i - 1)
            else
                n = n + 1; out[n] = "?"
            end
        end
    end
    return table.concat(out)
end

return M
