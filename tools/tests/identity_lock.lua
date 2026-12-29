-- Run: lua tools/tests/identity_lock.lua
-- Host test for services/identity_lock, the Lua layer over the C++ wrap
-- ceremony: argument checks, forwarding to ez.identity, and the
-- identity/unlocked bus post. The ceremony itself is tested in
-- tools/tests/identity/test_identity_wrap.cpp.
package.path = 'lua/?.lua;' .. package.path

local calls, posts = {}, {}
local state = { wrapped = false, locked = false, pass = nil }
ez = {
    bus = { post = function(topic, payload) posts[#posts + 1] = { topic, payload } end },
    identity = {
        is_wrapped = function() return state.wrapped end,
        is_locked = function() return state.locked end,
        wrap = function(p)
            calls[#calls + 1] = 'wrap'
            state.wrapped, state.pass = true, p
            return true
        end,
        unlock_with_passphrase = function(p, name)
            calls[#calls + 1] = 'unlock:' .. tostring(name)
            if p ~= state.pass then return false, 'auth failed' end
            state.locked = false
            return true
        end,
        unwrap = function(p)
            calls[#calls + 1] = 'unwrap'
            if p ~= state.pass then return false, 'auth failed' end
            state.wrapped = false
            return true
        end,
        change_passphrase = function(old, new)
            calls[#calls + 1] = 'change'
            if old ~= state.pass then return false, 'auth failed' end
            state.pass = new
            return true
        end,
    },
}
local lock = require('services.identity_lock')

-- No binding may hand out key bytes any more.
for _, name in ipairs({ 'get_privkey_for_wrap', 'write_plain_privkey', 'unlock' }) do
    assert(ez.identity[name] == nil)
end

local ok, err = lock.wrap('abc')
assert(not ok and err == 'passphrase too short' and #calls == 0)
ok, err = lock.wrap(nil)
assert(not ok and err == 'passphrase required')
assert(lock.wrap('pw-test1') and lock.is_wrapped())

state.locked = true
ok, err = lock.remove('pw-test1')
assert(not ok and err == 'unlock first')
ok, err = lock.unlock('bad-pass')
assert(not ok and err == 'auth failed' and #posts == 0)
assert(lock.unlock('pw-test1', 'Name'))
assert(calls[#calls] == 'unlock:Name')
assert(#posts == 1 and posts[1][1] == 'identity/unlocked' and posts[1][2].unlocked == true)

ok, err = lock.change('pw-test1', 'x')
assert(not ok and err == 'passphrase too short')
ok, err = lock.change('wrong-old', 'pw-test2')
assert(not ok and err == 'auth failed')
assert(lock.change('pw-test1', 'pw-test2'))
ok, err = lock.remove('pw-test1')
assert(not ok and err == 'auth failed' and lock.is_wrapped())
assert(lock.remove('pw-test2') and not lock.is_wrapped())
ok, err = lock.remove('pw-test2')
assert(not ok and err == 'not wrapped')

print('identity_lock: ok')
