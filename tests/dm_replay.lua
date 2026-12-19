-- Run from the repository root: lua tests/dm_replay.lua
-- Host tests for the inbound DM replay guard (issue #188).
package.path = 'lua/?.lua;' .. package.path
local files, nodes = {}, {}
-- Stand-in for the firmware SHA-256: any deterministic digest works for
-- identity comparison, so use a simple FNV-style mix padded to 32 bytes.
local function fake_sha(s)
  local h = 2166136261
  for i = 1, #s do h = ((h ~ s:byte(i)) * 16777619) & 0xFFFFFFFF end
  return string.pack('<I4', h) .. string.rep('\0', 28)
end
ez = {
  crypto = {sha256 = fake_sha},
  storage = {
    exists = function(p) return files[p] ~= nil end,
    read_file = function(p) return files[p] end,
    write_file = function(p, d) files[p] = d return true end,
  },
  mesh = {get_nodes = function() return nodes end},
  log = function() end,
}
local r = require('services.dm_replay')
local A = string.rep('AB', 32)
local B = string.rep('CD', 32)
local function pt(ts, text, attempt, ext)
  return string.pack('<I4', ts) .. string.char(attempt or 0) .. text
    .. (ext and ('\0' .. string.char(ext)) or '')
end
local function reboot() r._reset() end

-- Replay: same packet accepted once, rejected after other messages and
-- after a reboot.
local m1 = pt(1000, 'hello')
assert(r.check(A, m1) == 'new')
assert(r.check(A, m1) == 'dup')
assert(r.check(A, pt(1010, 'other')) == 'new')
assert(r.check(A, m1) == 'dup')
reboot()
assert(r.check(A, m1) == 'dup')
-- Same identity from a different peer is independent.
assert(r.check(B, m1) == 'new')

-- Retry: stock MeshCore bumps the attempt bits and the extended byte
-- after the NUL; still the same message.
assert(r.check(A, pt(1020, 'retry me', 0)) == 'new')
assert(r.check(A, pt(1020, 'retry me', 1)) == 'dup')
assert(r.check(A, pt(1020, 'retry me', 3, 4)) == 'dup')
-- Same timestamp, different text is a different message.
assert(r.check(A, pt(1020, 'retry you')) == 'new')

-- Out of order: older-but-unseen messages within the ring are accepted.
assert(r.check(A, pt(1015, 'late')) == 'new')
assert(r.check(A, pt(1005, 'later')) == 'new')
-- Fill the ring so the oldest entries are evicted into the floor.
for i = 1, r.RING_SIZE do assert(r.check(A, pt(2000 + i, 'n' .. i)) == 'new') end
assert(r.check(A, m1) == 'stale')
assert(r.check(A, pt(1005, 'later')) == 'stale')
assert(r.check(A, pt(1001, 'never seen but below floor')) == 'stale')
reboot()
assert(r.check(A, pt(2000 + r.RING_SIZE, 'n' .. r.RING_SIZE)) == 'dup')
assert(r.check(A, pt(1015, 'late')) == 'stale')

-- Clock reset: peer's clock jumps back. Without evidence, drop.
assert(r.check(A, pt(50, 'after reset')) == 'stale')
-- Peer's newest signed ADVERT is also from the new (low) clock: rebase.
nodes = {{pub_key_hex = A:lower(), advert_timestamp = 60}}
assert(r.check(A, pt(50, 'after reset')) == 'new')
assert(r.check(A, pt(50, 'after reset')) == 'dup')
assert(r.check(A, pt(70, 'next')) == 'new')
-- A captured message from far before the ADVERT is still rejected.
nodes = {{pub_key_hex = A, advert_timestamp = 100000}}
assert(r.check(A, pt(40, 'old capture')) == 'stale')
reboot()
assert(r.check(A, pt(70, 'next')) == 'dup')
-- Peer with an unset clock (timestamp 0) still gets its first message.
assert(r.check(string.rep('EF', 32), pt(0, 'zero clock')) == 'new')

-- Persistence stays bounded.
for i = 1, r.MAX_PEERS + 10 do
  assert(r.check(string.format('%016X', i) .. string.rep('0', 48), pt(i, 'x')) == 'new')
end
local lines = 0
for _ in files[r.SAVE_PATH]:gmatch('[^\n]+') do lines = lines + 1 end
assert(lines == r.MAX_PEERS)
assert(#files[r.SAVE_PATH] < r.MAX_PEERS * 170)
print('dm replay tests passed')
