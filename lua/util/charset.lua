-- Shared text policy for strings drawn with the on-device bitmap fonts.
--
-- The fonts differ in what they cover beyond printable ASCII (Ark Pixel
-- has Latin-1 and General Punctuation, Cozette and Spleen far less), so
-- the one policy that renders correctly in every font is: printable
-- ASCII only. Common typographic characters are mapped to their ASCII
-- look-alikes, and every other non-ASCII character becomes a single "?".
-- Decoding is UTF-8 aware, so one multi-byte character never turns into
-- several "?" and later byte-wise truncation cannot split a character.
--
-- Emoji are the exception: the display draws them inline as 1-bit glyphs
-- (ez.display.has_emoji), and anything else in the emoji blocks as a
-- dotted placeholder. charset.display() and charset.map_non_emoji() keep
-- every emoji cluster whose base is either -- including its skin
-- tone, variation selector and ZWJ joins, which the renderer folds into the
-- base -- and treat everything else as before. Without the binding (host
-- tests, older firmware) no emoji is drawable and the result is ASCII.

local charset = {}

-- Codepoint -> ASCII replacement for typographic characters peers and
-- phone keyboards commonly insert. This is the one mapping table: other
-- modules (util.chat_ascii, What's New, notifications, screens) call
-- charset.display() / charset.ascii() instead of keeping their own.
local MAP = {
    [0x00A0] = " ",   -- no-break space
    [0x00AB] = "<<", [0x00BB] = ">>",
    [0x00B7] = "|",   -- middle dot
    [0x2010] = "-", [0x2011] = "-", [0x2012] = "-",
    [0x2013] = "-",   -- en dash
    [0x2014] = "--",  -- em dash
    [0x2015] = "-",
    [0x2018] = "'", [0x2019] = "'", [0x201A] = "'", [0x201B] = "'",
    [0x201C] = '"', [0x201D] = '"', [0x201E] = '"', [0x201F] = '"',
    [0x2022] = "*",   -- bullet
    [0x2026] = "...", -- ellipsis
    [0x2032] = "'", [0x2033] = '"',
    [0x2039] = "<", [0x203A] = ">",
    [0x2190] = "<-", [0x2192] = "->",
    [0x2212] = "-",   -- minus sign
}

--- Return `s` reduced to printable ASCII (0x20..0x7E). Control bytes and
--- invalid UTF-8 bytes become "?"; each valid multi-byte character becomes
--- its MAP replacement or a single "?".
--- @function ascii(s)
function charset.ascii(s)
    s = tostring(s or "")
    if not s:find("[^\32-\126]") then return s end
    local out, i, n = {}, 1, #s
    while i <= n do
        local b = s:byte(i)
        local len, cp = 1, nil
        if b >= 0x20 and b <= 0x7E then
            out[#out + 1] = string.char(b)
        else
            if b >= 0xC2 and b <= 0xDF then len = 2; cp = b & 0x1F
            elseif b >= 0xE0 and b <= 0xEF then len = 3; cp = b & 0x0F
            elseif b >= 0xF0 and b <= 0xF4 then len = 4; cp = b & 0x07 end
            if cp then
                for k = 1, len - 1 do
                    local c = s:byte(i + k)
                    if not c or c < 0x80 or c > 0xBF then cp = nil; len = 1; break end
                    cp = (cp << 6) | (c & 0x3F)
                end
            end
            out[#out + 1] = (cp and MAP[cp]) or "?"
        end
        i = i + len
    end
    return table.concat(out)
end


-- Decode the UTF-8 scalar at byte i. Returns cp, length; cp is nil for an
-- invalid or truncated sequence (length 1).
local function decode(s, i)
    local b = s:byte(i)
    if not b then return nil, 0 end
    if b < 0x80 then return b, 1 end
    local len, cp, min
    if b >= 0xC2 and b <= 0xDF then len, cp, min = 2, b & 0x1F, 0x80
    elseif b >= 0xE0 and b <= 0xEF then len, cp, min = 3, b & 0x0F, 0x800
    elseif b >= 0xF0 and b <= 0xF4 then len, cp, min = 4, b & 0x07, 0x10000
    else return nil, 1 end
    for k = 1, len - 1 do
        local c = s:byte(i + k)
        if not c or c < 0x80 or c > 0xBF then return nil, 1 end
        cp = (cp << 6) | (c & 0x3F)
    end
    if cp < min or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF) then return nil, 1 end
    return cp, len
end
charset.decode = decode

-- Same set as emoji_text::isModifier in src/util/emoji_text.h.
local function is_modifier(cp)
    return cp == 0xFE0E or cp == 0xFE0F or cp == 0x200D or cp == 0x20E3
        or (cp >= 0x1F3FB and cp <= 0x1F3FF) or (cp >= 0xE0020 and cp <= 0xE007F)
end
charset.is_modifier = is_modifier

local function is_ri(cp) return cp >= 0x1F1E6 and cp <= 0x1F1FF end

-- Same blocks as emoji_text::isEmojiRange in src/util/emoji_text.h: the
-- renderer draws these as an emoji glyph or, without one, a placeholder.
local function in_emoji_range(cp)
    return (cp >= 0x1F000 and cp <= 0x1FAFF) or (cp >= 0x2600 and cp <= 0x27BF)
        or (cp >= 0x2300 and cp <= 0x23FF) or (cp >= 0x2B00 and cp <= 0x2BFF)
        or (cp >= 0x25A0 and cp <= 0x25FF)
        or cp == 0x203C or cp == 0x2049 or cp == 0x2122 or cp == 0x2139
        or cp == 0x24C2 or cp == 0x3030 or cp == 0x303D or cp == 0x3297 or cp == 0x3299
end

-- Can the display draw `cp` as an emoji (real glyph or placeholder)?
-- False everywhere when the firmware has no emoji renderer.
local function has_glyph(cp)
    local d = rawget(_G, "ez") and ez.display
    if not (d and d.has_emoji) then return false end
    return d.has_emoji(cp) or in_emoji_range(cp)
end

-- End (exclusive byte index) of the modifiers / ZWJ joins starting at i,
-- mirroring absorbModifiers() in src/util/emoji_text.cpp.
local function absorb(s, i)
    local n = #s
    while i <= n do
        local cp, l = decode(s, i)
        if cp == 0x200D then
            i = i + l
            local cp2, l2 = decode(s, i)
            if not cp2 or cp2 < 0x80 then break end
            i = i + l2
        elseif cp and is_modifier(cp) then
            i = i + l
        else
            break
        end
    end
    return i
end

--- If a drawable emoji cluster starts at byte i, return the byte index just
--- past it; otherwise nil. Country flags (regional-indicator pairs) count as
--- drawable; they render as a generic flag glyph.
--- @function emoji_at(s, i)
function charset.emoji_at(s, i)
    local cp, l = decode(s, i)
    if not cp or cp < 0x80 then return nil end
    if is_ri(cp) then
        local cp2, l2 = decode(s, i + l)
        if cp2 and is_ri(cp2) and has_glyph(0x1F600) then return absorb(s, i + l + l2) end
        return nil
    end
    if not has_glyph(cp) then return nil end
    return absorb(s, i + l)
end

--- Apply `fn` to every run of `s` outside drawable emoji clusters and keep
--- the clusters byte for byte. Stray modifiers (a variation selector or
--- keycap mark with no drawable emoji in front) are dropped, since the
--- renderer gives them no width anyway.
--- @function map_non_emoji(s, fn)
function charset.map_non_emoji(s, fn)
    s = tostring(s or "")
    -- Every emoji glyph and modifier is at or above U+2000 (lead byte E2+).
    if not s:find("[\226-\244]") then return fn(s) end
    local out, run_start, i, n = {}, 1, 1, #s
    while i <= n do
        local e = charset.emoji_at(s, i)
        local cp, l = decode(s, i)
        if e or (cp and cp >= 0x80 and is_modifier(cp)) then
            if i > run_start then out[#out + 1] = fn(s:sub(run_start, i - 1)) end
            if e then out[#out + 1] = s:sub(i, e - 1); i = e else i = i + l end
            run_start = i
        else
            i = i + math.max(l, 1)
        end
    end
    if run_start <= n then out[#out + 1] = fn(s:sub(run_start)) end
    return table.concat(out)
end

--- Like ascii(), but drawable emoji are kept (see the module comment).
--- Use for any peer- or user-supplied string that reaches draw_text.
--- @function display(s)
function charset.display(s)
    return charset.map_non_emoji(s, charset.ascii)
end

--- Byte index just past the character (or emoji cluster) starting at i.
--- Use for cursor movement and truncation so an emoji is never split.
--- @function next_boundary(s, i)
function charset.next_boundary(s, i)
    local n = #s
    if i > n then return n + 1 end
    local e = charset.emoji_at(s, i)
    if e then return e end
    local cp, l = decode(s, i)
    i = i + math.max(l, 1)
    -- Keep trailing modifiers with their character (keycap "1" FE0F 20E3).
    if cp then
        while i <= n do
            local c2, l2 = decode(s, i)
            if not c2 or not is_modifier(c2) or c2 == 0x200D then break end
            i = i + l2
        end
    end
    return i
end

--- Byte count of the longest prefix of the first `bytes` bytes that ends on
--- a character / cluster boundary. `prev_boundary(s, #s)` is the start of
--- the last character, i.e. what Backspace should keep.
--- @function prev_boundary(s, bytes)
function charset.prev_boundary(s, bytes)
    local i, last = 1, 0
    while i <= bytes do
        local nx = charset.next_boundary(s, i)
        if nx - 1 > bytes then break end
        last = i - 1
        i = nx
    end
    return last
end

return charset
