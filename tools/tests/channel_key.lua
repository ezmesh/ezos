-- Host test for util/channel_key (raw MeshCore channel keys, issue #362)
-- and the channels service persistence of raw-key vs password channels.
package.path = 'lua/?.lua;' .. package.path
local ck = require('util.channel_key')

local function bytes(hex) return (hex:gsub('..', function(b) return string.char(tonumber(b, 16)) end)) end

-- Stock MeshCore Public channel key (MeshCore companion_radio).
local PUB = '8b3387e9c5cdea6ac9e5edbaa115cd72'
assert(ck.parse_hex(PUB) == bytes(PUB))
assert(ck.parse_hex(PUB:upper()) == bytes(PUB))
assert(ck.to_hex(bytes(PUB)) == PUB)
assert(ck.parse_hex('8b3387e9 c5cdea6a c9e5edba a115cd72') == bytes(PUB))
assert(ck.parse_hex('8b:33:87:e9:c5:cd:ea:6a:c9:e5:ed:ba:a1:15:cd:72') == bytes(PUB))
assert(ck.grouped(PUB) == '8b3387e9 c5cdea6a c9e5edba a115cd72')
-- Not keys: wrong length, non-hex, nil. These stay passwords.
assert(ck.parse_hex(PUB:sub(1, 31)) == nil)
assert(ck.parse_hex(PUB .. '0') == nil)
assert(ck.parse_hex('zz' .. PUB:sub(3)) == nil)
assert(ck.parse_hex('hiking') == nil)
assert(ck.parse_hex(nil) == nil)
assert(ck.to_hex('short') == nil)
for i = 0, 255 do
    local k = string.rep(string.char(i), 16)
    assert(ck.parse_hex(ck.to_hex(k)) == k)
end

-- Hashtag channels: stock MeshCore key = SHA-256("#name")[0..16]; ezOS
-- derives the same with the name as password. Checked with sha256sum.
local h = io.popen("printf '%s' '#test' | sha256sum"):read('*l')
if h then
    local expect = h:sub(1, 32)
    assert(expect == '9cd8fcf22a47333b591d96a2b848b73f', expect)
end

-- Channels service: raw-key and password channels persist and reload.
local prefs = {}
local derived = {}
_G.ez = {
    log = function() end,
    storage = {
        get_pref = function(k, d) if prefs[k] ~= nil then return prefs[k] end return d end,
        set_pref = function(k, v) prefs[k] = v return true end,
        remove_pref = function(k) prefs[k] = nil end,
    },
    crypto = {
        public_channel_key = function() return bytes(PUB) end,
        derive_channel_key = function(p) derived[#derived + 1] = p return ('P' .. p .. string.rep('x', 16)):sub(1, 16) end,
        channel_hash = function(k) return k:byte(1) end,
    },
    mesh = { on_group_packet = function() end, is_initialized = function() return true end },
    bus = { post = function() end, subscribe = function() end },
    system = { set_timer = function() return 1 end, cancel_timer = function() end },
}
package.loaded['services.history_store'] = {
    is_loaded = function() return false end, load = function() end,
    save = function() end, remove = function() end,
}
local ch = require('services.channels')
local key = bytes('00112233445566778899aabbccddeeff')
assert(ch.join_with_key('#raw', key))
assert(ch.join('#pw', 'secret'))
assert(not ch.join_with_key('#bad', 'short'))
assert(not ch.join_with_key('#Public', key))
assert(ch.get_key_hex('#raw') == '00112233445566778899aabbccddeeff')
assert(ch.is_private('#raw') and ch.is_private('#pw'))
assert(ch.get_info('#raw').raw_key and ch.get_info('#raw').password == nil)
local saved
for k, v in pairs(prefs) do if v:find('#raw') then saved = v end end
assert(saved and saved:find('#raw||0|00112233445566778899aabbccddeeff', 1, true), saved)
assert(saved:find('#pw|secret|0', 1, true))

-- Reload from prefs in a fresh module: raw key used as-is, password
-- channel re-derived, and an older 3-field entry still loads.
prefs.joined_channels = prefs.joined_channels .. ';#old|legacy|1'
package.loaded['services.channels'] = nil
derived = {}
local ch2 = require('services.channels')
ch2.init()
assert(ch2.get_info('#raw').key == key and ch2.get_info('#raw').raw_key)
assert(ch2.get_info('#pw').password == 'secret' and not ch2.get_info('#pw').raw_key)
assert(ch2.get_info('#old').password == 'legacy' and ch2.get_info('#old').hidden)
for _, p in ipairs(derived) do assert(p ~= '' and p ~= nil, 'raw key channel must not derive') end
print('channel_key: ok')
