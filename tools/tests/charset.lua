-- Run from the repository root: lua tools/tests/charset.lua
package.path = 'lua/?.lua;' .. package.path
local cs = require('util.charset')

local function eq(got, want, label)
    if got ~= want then
        error(string.format('%s: got %q, want %q', label, tostring(got), tostring(want)), 2)
    end
end

-- decode: valid sequences of every length
local function dec(s) local cp, nxt = cs.decode(s, 1); return cp, nxt end
eq(select(1, dec('A')), 0x41, 'ascii')
eq(select(1, dec('\xC3\xA9')), 0xE9, 'e-acute')
eq(select(1, dec('\xE2\x80\x94')), 0x2014, 'em dash')
eq(select(1, dec('\xE2\x82\xAC')), 0x20AC, 'euro')
eq(select(1, dec('\xF0\x9F\x98\x80')), 0x1F600, 'emoji')
eq(select(2, dec('\xE2\x80\x94')), 4, 'em dash length')

-- decode: malformed input returns nil and advances one byte
for label, bad in pairs({
    stray_continuation = '\x80',
    overlong_2 = '\xC0\xAF',
    overlong_3 = '\xE0\x80\xAF',
    surrogate = '\xED\xA0\x80',
    too_big = '\xF4\x90\x80\x80',
    truncated_2 = '\xC3',
    truncated_3 = '\xE2\x80',
    bad_continuation = '\xC3\x28',
    ff = '\xFF',
}) do
    local cp, nxt = dec(bad)
    eq(cp, nil, label)
    eq(nxt, 2, label .. ' advance')
end

-- coverage
for _, cp in ipairs({0x20, 0x7E, 0xA0, 0xE9, 0xFF, 0xB7, 0x2013, 0x2014, 0x2018,
        0x2019, 0x201C, 0x201D, 0x2022, 0x2026, 0x20AC, 0x2190, 0x2191, 0x2192, 0x2193}) do
    assert(cs.is_covered(cp), string.format('U+%04X should be covered', cp))
end
for _, cp in ipairs({0x1F, 0x7F, 0x80, 0x9F, 0xAD, 0x100, 0x2015, 0x2194, 0x4E2D, 0x1F600}) do
    assert(not cs.is_covered(cp), string.format('U+%04X should not be covered', cp))
end

-- sanitize
local S = cs.sanitize
eq(S('plain'), 'plain', 'ascii passthrough')
eq(S('Jos\xC3\xA9'), 'Jos\xC3\xA9', 'Latin-1 kept')
eq(S('a \xE2\x80\x94 b'), 'a \xE2\x80\x94 b', 'em dash kept')
eq(S('\xE2\x82\xAC5 \xE2\x86\x92'), '\xE2\x82\xAC5 \xE2\x86\x92', 'euro and arrow kept')
eq(S('\x01\x02\x03BAD'), 'BAD', 'control chars stripped')
eq(S('a\0b'), 'ab', 'NUL stripped')
eq(S('a\x7Fb\xC2\x85c'), 'abc', 'DEL and C1 stripped')
eq(S('a\xFFb\x80c'), 'abc', 'invalid UTF-8 stripped')
eq(S('a\xE2\x80'), 'a', 'truncated tail stripped')
eq(S('\xE4\xB8\xAD\xE6\x96\x87'), '??', 'uncovered CJK replaced one per character')
eq(S('hi \xF0\x9F\x98\x80!'), 'hi ?!', 'emoji replaced by one ?')
eq(S('a\xC2\xADb'), 'ab', 'soft hyphen stripped')
eq(S('a\xE2\x80\x8Bb'), 'ab', 'zero-width space stripped')
eq(S('a\tb\nc'), 'abc', 'whitespace stripped by default')
eq(S('a\tb\nc', { keep_whitespace = true }), 'a\tb\nc', 'keep_whitespace')
eq(S(nil), nil, 'nil passthrough')
eq(S(42), 42, 'non-string passthrough')
eq(S(''), '', 'empty')

print('charset tests passed')
