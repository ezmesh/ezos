-- Run from the repository root: lua tools/tests/untrusted_packets.lua
-- Covers issues #192 (unauthenticated ADVERTs must not rename contacts)
-- and #197 (pending DM ciphertexts: caps, TTL, try-once, plaintext check).
package.path = 'lua/?.lua;' .. package.path

-- ---------------------------------------------------------------------
-- services.dm_pending
-- ---------------------------------------------------------------------
local P = require('services.dm_pending')
local function key(i) return string.format('%064X', i) end
local function inner(ts, flags, text)
    return string.pack('<I4B', ts, flags) .. text
end

-- Global cap: the oldest entry is evicted once MAX is reached.
local buf = P.new()
for i = 1, P.MAX + 5 do P.stash(buf, i % 200, 'ct' .. i, -90, 5, i) end
assert(buf.count == P.MAX)
for id in pairs(buf.entries) do assert(id > 5) end

-- Per-hash cap: one src_hash cannot hold more than MAX_PER_HASH entries,
-- and flooding it does not evict entries for other hashes.
buf = P.new()
P.stash(buf, 0x11, 'victim', 0, 0, 1)
for i = 1, 50 do P.stash(buf, 0x22, 'flood' .. i, 0, 0, 1 + i) end
local n22 = 0
for _, p in pairs(buf.entries) do if p.src_hash == 0x22 then n22 = n22 + 1 end end
assert(n22 == P.MAX_PER_HASH and buf.count == P.MAX_PER_HASH + 1)
assert(#P.claim_candidates(buf, 0x11, key(1), 100) == 1)

-- TTL: entries older than TTL_MS are dropped on prune / claim.
buf = P.new()
P.stash(buf, 0x33, 'old', 0, 0, 0)
P.stash(buf, 0x33, 'new', 0, 0, P.TTL_MS)
assert(#P.claim_candidates(buf, 0x33, key(2), P.TTL_MS + 1) == 1)
assert(buf.count == 1)

-- Try-once: the same (entry, pubkey) pair is only offered once, so
-- repeated contacts/changed or ADVERT events can't re-roll a 2-byte MAC.
buf = P.new()
P.stash(buf, 0x44, 'x', 0, 0, 1)
assert(#P.claim_candidates(buf, 0x44, key(3), 2) == 1)
assert(#P.claim_candidates(buf, 0x44, key(3):lower(), 3) == 0)
assert(#P.claim_candidates(buf, 0x44, key(4), 4) == 1)
assert(#P.claim_candidates(buf, 0x45, key(5), 5) == 0)

-- Plaintext validation.
local ts, flags, text, stripped = P.parse_plaintext(inner(1700000000, 1, 'hello') .. '\0\0\0')
assert(ts == 1700000000 and flags == 1 and text == 'hello')
assert(stripped == inner(1700000000, 1, 'hello'))
assert(select(2, P.parse_plaintext(inner(1, 0, 'caf\xC3\xA9 \xE2\x86\x92 ok\n'))) == 0)
assert(not P.parse_plaintext(inner(1, 0, '')))                  -- empty
assert(not P.parse_plaintext(inner(1, 2 << 2, 'signed')))       -- txt_type 2
assert(not P.parse_plaintext(inner(1, 0, 'a\1b')))              -- control byte
assert(not P.parse_plaintext(inner(1, 0, 'a\x7Fb')))            -- DEL
assert(not P.parse_plaintext(inner(1, 0, '\xC3')))              -- truncated UTF-8
assert(not P.parse_plaintext(inner(1, 0, '\xFF\xFE')))          -- invalid UTF-8
assert(not P.parse_plaintext('short'))

-- Random plaintexts that slipped past a 2-byte MAC should essentially
-- never pass: a 27-byte random block (one AES block after the header,
-- minus padding) must be rejected in all trials.
math.randomseed(1234)
local passed = 0
for _ = 1, 20000 do
    local t = {}
    for i = 1, 32 do t[i] = string.char(math.random(0, 255)) end
    if P.parse_plaintext(table.concat(t)) then passed = passed + 1 end
end
assert(passed == 0, 'random blobs accepted: ' .. passed)

-- ---------------------------------------------------------------------
-- services.contacts: mesh/node_discovered must be sig-verified to rename
-- ---------------------------------------------------------------------
local prefs, subs = {}, {}
package.preload['services.notifications'] = function() return {post = function() end} end
ez = {
    storage = {
        get_pref = function(k, d) return prefs[k] or d end,
        remove_pref = function(k) prefs[k] = nil return true end,
        set_pref = function(k, v) prefs[k] = v return true end,
    },
    bus = {subscribe = function(t, fn) subs[t] = fn end, post = function() end},
    system = {get_time_unix = function() return 1 end},
    log = function() end,
}
local contacts = require('services.contacts')
contacts.init()
assert(contacts.add(key(7), 'Alice'))
local on_node = subs['mesh/node_discovered']
on_node('mesh/node_discovered', {pub_key_hex = key(7), name = 'Mallory', sig_valid = false})
assert(contacts.get(key(7)).name == 'Alice')
on_node('mesh/node_discovered', {pub_key_hex = key(7), name = 'Mallory'})
assert(contacts.get(key(7)).name == 'Alice')
on_node('mesh/node_discovered', {pub_key_hex = key(7), name = 'Alice2', sig_valid = true})
assert(contacts.get(key(7)).name == 'Alice2')

print('untrusted packet tests passed')
