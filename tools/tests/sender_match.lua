-- Host test for lua/util/sender_match.lua: run `lua tools/tests/sender_match.lua` from the repo root.
package.path = 'lua/?.lua;' .. package.path
local sm = require('util.sender_match')

local contacts = { { pub_key_hex = 'aa', name = 'Alice' }, { pub_key_hex = 'bb', name = 'Bob' } }
local nodes = {
    { pub_key_hex = 'aa', name = 'Alice', sig_valid = true },
    { pub_key_hex = 'cc', name = 'Carol', sig_valid = true },
    { pub_key_hex = 'dd', name = 'Dave',  sig_valid = false },
    { pub_key_hex = 'b2', name = 'Bob',   sig_valid = true },
}

local r = sm.resolve('Alice', contacts, nodes)
assert(r.kind == 'contact' and r.key == 'aa', 'contact also heard as node')
r = sm.resolve('Carol', contacts, nodes)
assert(r.kind == 'node' and r.key == 'cc', 'heard node')
assert(sm.resolve('Dave', contacts, nodes).kind == 'none', 'unsigned node ignored')
r = sm.resolve('Bob', contacts, nodes)
assert(r.kind == 'ambiguous' and r.count == 2, 'two keys share a name')
assert(sm.resolve('Unknown', contacts, nodes).kind == 'none', 'placeholder name')
assert(sm.resolve('', contacts, nodes).kind == 'none', 'empty name')
assert(sm.resolve('Zed', nil, nil).kind == 'none', 'no lists')
print('sender_match: ok')
