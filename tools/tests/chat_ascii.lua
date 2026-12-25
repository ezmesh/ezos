package.path = 'lua/?.lua;' .. package.path
local ascii = require('util.chat_ascii')
local bytes = {}
for i = 0, 255 do bytes[#bytes + 1] = string.char(i) end
local clean = ascii.text(table.concat(bytes))
assert(#clean == 256)
for i = 0, 255 do
    assert(clean:byte(i + 1) == ((i >= 32 and i <= 126) and i or 63))
end
assert(ascii.text(nil) == nil)
assert(ascii.text('a \xE2\x80\x94 b \xE2\x80\x9Cq\xE2\x80\x9D it\xE2\x80\x99s\xE2\x80\xA6 \xC2\xB7') == 'a -- b "q" it\'s... |')
assert(ascii.text('\xE2\x86\x92x') == '->x')
assert(ascii.text('\xE2\x88\x9Ex') == '?x', 'one ? per character, not per byte')

-- Exercise the real channel receive callback, with only hardware/crypto mocked.
local callback, event, plaintext
_G.ez = {
    log = function() end,
    storage = { get_pref = function(_, default) return default end },
    crypto = {
        public_channel_key = function() return string.rep('k', 16) end,
        channel_hash = function() return 7 end,
        hmac_sha256 = function() return 'ok' end,
        aes128_ecb_decrypt = function() return plaintext end,
    },
    mesh = {
        on_group_packet = function(fn) callback = fn end,
        get_path_hash = function() return 1 end,
        is_initialized = function() return true end,
        get_nodes = function() return {{path_hash = 2, name = 'fallback\0'}} end,
    },
    bus = { subscribe = function() end, post = function(topic, msg) if topic == 'channel/message' then event = msg end end },
}
local channels = require('services.channels')
channels.init()
local function receive(content, sender, text, timestamp)
    plaintext = string.char(123, 0, 0, 0, 0) .. content
    callback({channel_hash = 7, sender_hash = 2, data = 'ok' .. string.rep('x', 16)})
    assert(event.sender_name == sender, event.sender_name)
    assert(event.text == text, event.text)
    assert(event.timestamp == (timestamp or 123))
    local h = channels.get_history('#Public')
    assert(h[#h] == event)
end
receive('\1\2\3BAD: hello\0world\255', '???BAD', 'hello?world?')
receive('plain\0text', 'Unknown', 'plain?text')
receive('room: ' .. string.char(42,0,0,0,0) .. 'inner: a\0b', 'inner', 'a?b', 42)
receive('room: ' .. string.char(42,0,0,0,0) .. '\1bad: text', 'room', '*?????bad: text')

-- The DM history boundary is shared by live and retroactive reception.
package.loaded['services.contacts'] = {is_contact = function(k) return k == 'FRIEND' end}
package.loaded['services.dm_replay'] = {}
package.loaded['services.dm_pending'] = {new = function() return {} end}
ez.system = {set_timer = function() return 1 end}
local dm = require('services.direct_messages')
local store
for i = 1, 100 do
    local name, value = debug.getupvalue(dm.send, i)
    if not name then break end
    if name == 'store_message' then store = value end
end
assert(store)
local msg = {sender_name = 'bad\0name', text = 'a\1\255b', timestamp = 1}
store('fixture', msg)
assert(msg.sender_name == 'bad?name' and msg.text == 'a??b')
print('chat ASCII receive tests passed')
-- Outbound text remains byte-exact for late ACK reconstruction.
local outbound = {sender_name = 'me', text = 'a\nb', is_self = true, timestamp = 2}
store('fixture', outbound)
assert(outbound.text == 'a\nb')

-- Conversations opened by non-contacts are capped; contacts never drop.
store('FRIEND', {sender_name = 'f', text = 'hi', timestamp = 1})
for i = 1, 60 do
    store(string.format('S%03d', i), {sender_name = 's', text = 'x', timestamp = 100 + i})
end
local n, friend = 0, false
for i = 1, 100 do
    local name, value = debug.getupvalue(store, i)
    if not name then break end
    if name == 'conversations' then
        for k in pairs(value) do n = n + 1; if k == 'FRIEND' then friend = true end end
    end
end
assert(friend, 'contact conversation kept')
assert(n <= 33, 'stranger conversations capped, got ' .. n)
print('DM stranger cap tests passed')
