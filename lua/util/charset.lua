-- Shared text policy for strings drawn with the on-device bitmap fonts.
--
-- The fonts differ in what they cover beyond printable ASCII (Ark Pixel
-- has Latin-1 and General Punctuation, Cozette and Spleen far less), so
-- the one policy that renders correctly in every font is: printable
-- ASCII only. Common typographic characters are mapped to their ASCII
-- look-alikes, and every other non-ASCII character becomes a single "?".
-- Decoding is UTF-8 aware, so one multi-byte character never turns into
-- several "?" and later byte-wise truncation cannot split a character.

local charset = {}

-- Codepoint -> ASCII replacement for typographic characters peers and
-- phone keyboards commonly insert.
local MAP = {
    [0x00A0] = " ",   -- no-break space
    [0x00AB] = "<<", [0x00BB] = ">>",
    [0x00B7] = "|",   -- middle dot
    [0x2010] = "-", [0x2011] = "-", [0x2012] = "-",
    [0x2013] = "-",   -- en dash
    [0x2014] = "-",   -- em dash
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

return charset
