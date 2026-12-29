-- Run from the repository root: lua tools/tests/contacts.lua
package.path = 'lua/?.lua;' .. package.path
local prefs, fail, writes, events = {}, nil, 0, 0
local callback
package.preload['services.notifications'] = function() return {post = function() end} end
ez = {
 storage = {
  get_pref = function(k, d) return prefs[k] or d end,
  remove_pref = function(k) prefs[k] = nil return true end,
  set_pref = function(k, v)
   writes = writes + 1
   assert(#k <= 15 and #v + 1 <= 4000 and #v > 0)
   if fail and writes >= fail then return false end
   prefs[k] = v
   return true
  end,
 },
 bus = {subscribe = function(_, fn) callback = fn end,
        post = function() events = events + 1 end},
 system = {get_time_unix = function() return 1 end}, log = function() end,
}
local function reload()
 package.loaded['services.contacts'] = nil
 local c = require('services.contacts'); c.init(); return c
end
local function key(i) return string.format('%064x', i) end
prefs.contacts_v1 = key(1) .. '|Old|note|1;' .. key(2) .. '|Other||0|1'
local c = reload()
assert(c.count() == 2 and c.is_ack_enabled(key(1)) and c.is_known_by(key(2)))
assert(c.update(key(1), {name = 'Jo;Sam|100%', notes = 'a\0b;|%'}))
c = reload()
assert(c.get(key(1)).name == 'Jo;Sam|100%' and c.get(key(1)).notes == 'a\0b;|%')
for i = 3, 64 do assert(c.add(key(i), '12345678', string.rep('notes;', 20))) end
c = reload(); assert(c.count() == 64)
assert(not c.add(key(65), 'Overflow'))
-- Fail each chunk and the commit pointer independently.
local baseline = {}; for k,v in pairs(prefs) do baseline[k] = v end
writes = 0; assert(c.update(key(1), {name = 'Changed'})); local total = writes
for step = 1, total do
 prefs = {}; for k,v in pairs(baseline) do prefs[k] = v end
 c = reload(); writes = 0; fail = step; local before = events
 assert(not c.update(key(1), {name = 'Changed'}))
 assert(c.get(key(1)).name == 'Jo;Sam|100%' and events == before)
 c = reload(); assert(c.get(key(1)).name == 'Jo;Sam|100%')
end
fail = 1; writes = 0
assert(not c.remove(key(1))); assert(c.count() == 64)
fail = nil; assert(c.remove(key(1))); c = reload(); assert(c.count() == 63)
fail = 1; writes = 0; assert(not c.add(key(65), 'Failed')); c = reload(); assert(c.count() == 63)
fail = nil
for _, contact in ipairs(c.get_all()) do assert(c.remove(contact.pub_key_hex)) end
assert(reload().count() == 0)
print('contacts persistence tests passed')
