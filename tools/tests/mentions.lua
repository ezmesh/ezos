-- Run: lua tools/tests/mentions.lua
package.path = 'lua/?.lua;' .. package.path
local m = require('util.mentions')

local function eqlist(a, b)
    assert(#a == #b, ('len %d ~= %d'):format(#a, #b))
    for i = 1, #a do assert(a[i] == b[i], tostring(a[i]) .. ' ~= ' .. tostring(b[i])) end
end

-- Basic, spaces in names, several mentions.
local p = m.parse('hi @[Alice] and @[Bob Smith]!')
assert(#p == 2 and p[1].name == 'Alice' and p[2].name == 'Bob Smith')
assert(('hi @[Alice] and @[Bob Smith]!'):sub(p[1].s, p[1].e) == '@[Alice]')
-- Unclosed / empty / nested stay text.
assert(#m.parse('mail @[Alice no close') == 0)
assert(#m.parse('@[] and @[  ]') == 0)
local n = m.parse('@[broken @[Carol]')
assert(#n == 1 and n[1].name == 'Carol')
assert(#m.parse('foo@bar [x]') == 0)
assert(#m.parse(nil) == 0)
assert(#m.parse('@[' .. ('x'):rep(60) .. ']') == 0)
-- Trimmed and case-insensitive.
assert(m.mentions_name('yo @[ alice ]', 'Alice'))
assert(m.mentions_name('yo @[ALICE]', ' alice'))
assert(not m.mentions_name('yo alice', 'Alice'))
assert(not m.mentions_name('yo @[Alice', 'Alice'))
assert(not m.mentions_name('@[Alice]', ''))
assert(not m.mentions_name('@[Alicia]', 'Alice'))
eqlist(m.names('@[A] @[b] @[a] @[B C]'), { 'A', 'b', 'B C' })

-- Display form and spans.
local d, spans = m.display('hi @[Bob Smith], see @[Al]')
assert(d == 'hi @Bob Smith, see @Al', d)
assert(#spans == 2)
assert(d:sub(spans[1].s, spans[1].e) == '@Bob Smith')
assert(d:sub(spans[2].s, spans[2].e) == '@Al' and spans[2].name == 'Al')
local d2, s2 = m.display('plain')
assert(d2 == 'plain' and #s2 == 0)

-- Segments across a wrapped line break: "hi @Bob" / "Smith, see @Al".
local l1, l2 = 'hi @Bob', 'Smith, see @Al'
local seg1 = m.segments(l1, 1, spans)
assert(#seg1 == 2 and seg1[1].text == 'hi ' and seg1[2].text == '@Bob' and seg1[2].name == 'Bob Smith')
local seg2 = m.segments(l2, 9, spans)
assert(#seg2 == 3, #seg2)
assert(seg2[1].text == 'Smith' and seg2[1].name)
assert(seg2[2].text == ', see ' and not seg2[2].name)
assert(seg2[3].text == '@Al' and seg2[3].name == 'Al')
local seg3 = m.segments('no mention', 1, {})
assert(#seg3 == 1 and seg3[1].text == 'no mention')

-- find_previous.
local msgs = {
    { from = 'Alice', t = 'a1' }, { from = 'Bob', t = 'b1' },
    { from = 'alice', t = 'a2' }, { from = 'Bob', t = '@[Alice]?' },
    { from = 'Alice', t = 'a3' },
}
local function who(x) return x.from end
assert(m.find_previous(msgs, 4, 'Alice', who) == 3)
assert(m.find_previous(msgs, 3, 'ALICE', who) == 1)
assert(m.find_previous(msgs, 1, 'Alice', who) == nil)
assert(m.find_previous(msgs, 4, 'Carol', who) == nil)
assert(m.find_previous(msgs, nil, 'Bob', who) == 4)

print('mentions: ok')
